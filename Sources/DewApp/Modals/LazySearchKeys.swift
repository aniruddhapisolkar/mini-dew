import AppKit
import DewCore

/// One of the bar's glass keycaps (CommandBar/LazySearchRowViews.swift's `BarKeycap`) on Core Animation: a little
/// mechanical key made of glass. The key as the shared key table draws it (`KeyGlyph.face`: an SF Symbol at 10 pt
/// semibold, else its word or upper-cased character at 11 pt rounded medium; a saved "arrow.right" is an arrow, "\t" is
/// "tab"), primary at 85 % emphasized else secondary, 5 pt each side, at least 20 × 18; its
/// top a r5 continuous rect of white from 95 % to 55 % top to bottom (17 % to 6 % dark), a tint through the glass (45 %,
/// 55 % dark), a 0.5 pt rim of primary at 8 % (10 % dark) and the page rows' emboss; under it the key's side, 2 pt
/// taller, a r5.5 rect of black at 14 % (40 % dark). Pressed, the top travels the 2 pt down onto its side and loses its
/// emboss; nothing around it moves. 85 % opaque unless emphasized. Pressing springs (response 0.22, damping 0.82).
@MainActor
final class BarKeycap {
  /// How tall the key's side shows under its top: the travel a press takes up.
  static let travel: CGFloat = 2

  /// A key's size: the bar's (`standard`), or half again as big (`large`, Settings › Shortcuts' keys). Only the key's size, its
  /// corner (28 % of its height), its glyph and the gap between keys grow; its lines stay as thin (the 0.5 pt rim, the
  /// 2 pt side, the emboss's light and shadow: design rule G15).
  struct Metrics: Equatable {
    var minWidth: CGFloat
    var minHeight: CGFloat
    var pad: CGFloat
    var radius: CGFloat
    var symbolSize: CGFloat
    var textSize: CGFloat
    var gap: CGFloat
    static let standard = Metrics(minWidth: 20, minHeight: 18, pad: 5, radius: 5, symbolSize: 10, textSize: 11, gap: 4)
    static let large = Metrics(minWidth: 30, minHeight: 27, pad: 8, radius: 8, symbolSize: 15, textSize: 16, gap: 6)
  }

  let layer = StillLayer()
  private let side = StillLayer()
  private let top = StillLayer()
  private let glass = StillGradientLayer()
  private let tintFill = StillLayer()
  private let rim = StillShapeLayer()
  private let emboss = Emboss()
  private let glyph = StillLayer()
  /// The key's layout size: its top and the side showing under it.
  private(set) var size = CGSize.zero
  private var shownPressed: Bool?

  init() {
    layer.addSublayer(side)
    layer.addSublayer(top)
    for sub in [emboss.shadow, glass, tintFill, rim, emboss.light, glyph] as [CALayer] { top.addSublayer(sub) }
    glass.cornerRadius = 5
    glass.cornerCurve = .continuous
    glass.masksToBounds = true
    glass.startPoint = CGPoint(x: 0.5, y: 0)
    glass.endPoint = CGPoint(x: 0.5, y: 1)
    rim.fillColor = nil
    rim.lineWidth = 0.5
    tintFill.opacity = 0
  }

  private struct TextKey: Hashable {
    var text: String
    var ink: String
    var scale: CGFloat
    var size: CGFloat
  }

  private static var texts: [TextKey: (image: CGImage, size: CGSize)] = [:]

  /// A word or character key (`KeyGlyph.Face.text`, already upper-cased): 11 pt rounded medium (the metrics' size).
  static func text(_ string: String, ink: NSColor, appearance: NSAppearance, scale: CGFloat, size: CGFloat = 11) -> (image: CGImage, size: CGSize)? {
    guard !string.isEmpty else { return nil }
    let rgba = ink.rgba(for: appearance)
    let key = TextKey(text: string, ink: "\(rgba)", scale: scale, size: size)
    if let cached = texts[key] { return cached }
    let base = NSFont.systemFont(ofSize: size, weight: .medium)  // text-size: a keycap's face keeps its size
    let font = NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size) ?? base
    let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: ink])
    let measured = attributed.size()
    let size = CGSize(width: ceil(measured.width), height: ceil(measured.height))
    guard let image = Raster.draw(size: size, scale: scale, appearance: appearance, { attributed.draw(at: .zero) }) else { return nil }
    texts[key] = (image, size)
    return (image, size)
  }

  /// Draws the key and sizes `layer` (its bounds; the caller places it). A change of `pressed` springs.
  func update(_ token: String, emphasized: Bool, pressed: Bool, tint: NSColor?, appearance: NSAppearance, scale: CGFloat,
              metrics: Metrics = .standard) {
    let dark = ColorMath.isDark(appearance)
    let m = metrics
    let ink: NSColor = emphasized ? NSColor.labelColor.opacity(0.85) : .secondaryLabelColor
    var content = CGSize.zero
    glyph.contents = nil
    // The shared key table (`KeyGlyph`), as `BarKeycap.face`.
    switch KeyGlyph.face(for: token) {
    case .symbol(let name):
      if let image = SymbolImages.image(name, pointSize: m.symbolSize, weight: .semibold, color: ink, appearance: appearance, scale: scale) {
        image.apply(to: glyph)
        content = image.size
      }
    case .text(let string):
      if let drawn = Self.text(string, ink: ink, appearance: appearance, scale: scale, size: m.textSize) {
        glyph.contents = drawn.image
        glyph.contentsScale = scale
        content = drawn.size
      }
    }
    // `.padding(.horizontal, 5).frame(minWidth: 20, minHeight: 18)` (half again, large).
    let box = CGSize(width: max(m.minWidth, content.width + m.pad * 2), height: max(m.minHeight, content.height))
    size = CGSize(width: box.width, height: box.height + Self.travel)
    layer.bounds = CGRect(origin: .zero, size: size)
    // The side, the whole key's size.
    Shapes.fill(side, layer.bounds, radius: m.radius + 0.5)
    side.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.4 : 0.14).cgColor
    // The top, on it (moved by its transform when pressed).
    top.bounds = CGRect(origin: .zero, size: box)
    top.position = CGPoint(x: box.width / 2, y: box.height / 2)
    let topRect = top.bounds
    glass.frame = topRect
    glass.cornerRadius = m.radius
    glass.colors = [NSColor.white.withAlphaComponent(dark ? 0.17 : 0.95).cgColor, NSColor.white.withAlphaComponent(dark ? 0.06 : 0.55).cgColor]
    Shapes.fill(tintFill, topRect, radius: m.radius)
    // Tinted: the color through the glass (kept while it fades out).
    if let tint { tintFill.backgroundColor = tint.opacity(dark ? 0.55 : 0.45).cgColor(in: appearance) }
    rim.frame = topRect
    rim.path = Shapes.continuous(topRect.insetBy(dx: 0.25, dy: 0.25), radius: m.radius - 0.25)
    rim.strokeColor = NSColor.labelColor.opacity(dark ? 0.1 : 0.08).cgColor(in: appearance)
    emboss.update(rect: topRect, cornerRadius: m.radius, dark: dark, isOn: true)
    glyph.frame = CGRect(x: (box.width - content.width) / 2, y: (box.height - content.height) / 2, width: content.width, height: content.height)
    // `.animationWrapper(.spring(response: 0.22, dampingFraction: 0.82), value: pressed)`.
    let animation: Animation? = shownPressed.map { $0 != pressed } == true ? AnimationPolicy.app(.spring(response: 0.22, dampingFraction: 0.82)) : nil
    shownPressed = pressed
    LayerMotion.set(top, "transform.translation.y", to: pressed ? Self.travel : 0, animation: animation)
    LayerMotion.set(tintFill, "opacity", to: tint != nil ? 1 : 0, animation: animation)
    LayerMotion.set(emboss.shadow, "opacity", to: pressed ? 0 : 1, animation: animation)
    LayerMotion.set(emboss.light, "opacity", to: pressed ? 0 : 1, animation: animation)
    LayerMotion.set(layer, "opacity", to: emphasized ? 1 : 0.85, animation: animation)
  }
}

/// A row of the bar's keycaps (`BarKeys`): 4 pt apart, each its own size (`fixedSize`). A key in `pressed` is down and
/// takes `tint`. Drawn in one pass (`KeyStripLayer`), unless `DEW_COMMAND_ROWS_OLD=1` (`CommandBarKeys.drawn`): then a
/// `BarKeycap` a key, as before. Both look, size and press the same.
@MainActor
final class BarKeys {
  let layer = StillLayer()
  private var keys: [BarKeycap] = []
  private var strip: KeyStripLayer?
  /// What the drawn strip shows (its state at rest) and the press it showed last, per key.
  private var stripKey: StripKey?
  private var stripPressed: [Bool]?
  private(set) var size = CGSize.zero

  func update(_ tokens: [String], emphasized: Bool, pressed: Set<String> = [], tint: NSColor? = nil, appearance: NSAppearance, scale: CGFloat,
              metrics: BarKeycap.Metrics = .standard) {
    // The one-pass strip draws the bar's size only: larger keys are a cap each.
    if CommandBarKeys.drawn, metrics == .standard {
      for key in keys { key.layer.removeFromSuperlayer() }
      keys.removeAll()
      updateDrawn(tokens, emphasized: emphasized, pressed: pressed, tint: tint, appearance: appearance, scale: scale)
      return
    }
    strip?.removeFromSuperlayer()
    strip = nil
    stripKey = nil
    stripPressed = nil
    while keys.count < tokens.count {
      let key = BarKeycap()
      layer.addSublayer(key.layer)
      keys.append(key)
    }
    while keys.count > tokens.count { keys.removeLast().layer.removeFromSuperlayer() }
    for (key, token) in zip(keys, tokens) {
      let down = pressed.contains(token)
      key.update(token, emphasized: emphasized, pressed: down, tint: down ? tint : nil, appearance: appearance, scale: scale, metrics: metrics)
    }
    let height = keys.map { $0.size.height }.max() ?? 0
    var x: CGFloat = 0
    for key in keys {
      // Centered in the row (HStack's center alignment).
      key.layer.position = CGPoint(x: x + key.size.width / 2, y: height / 2)
      x += key.size.width + metrics.gap
    }
    size = CGSize(width: max(0, x - metrics.gap), height: height)
    layer.bounds = CGRect(origin: .zero, size: size)
  }

  /// Places the row with its top left at `origin`, in its superlayer's (top-down) coordinates.
  func place(at origin: CGPoint) {
    layer.position = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
  }

  /// Room for `tokens` with nothing drawn (`ModifierChipRoom`): the strip's size only, its keys gone.
  func reserve(_ tokens: [String], appearance: NSAppearance, scale: CGFloat) {
    for key in keys { key.layer.removeFromSuperlayer() }
    keys.removeAll()
    strip?.removeFromSuperlayer()
    strip = nil
    stripKey = nil
    stripPressed = nil
    size = Self.spec(tokens, appearance: appearance, scale: scale).size
    layer.bounds = CGRect(origin: .zero, size: size)
  }

  // MARK: Drawn in one pass

  private struct StripKey: Hashable {
    var tokens: [String]
    var emphasized: Bool
    var pressed: [Bool]
    var tint: String
    var appearance: String
    var scale: CGFloat
  }

  /// Pictures of strips at rest, by what they show (a row's keys look the same at every opening).
  private static var rests: [StripKey: CGImage] = [:]
  /// The strips' specs, by tokens, appearance and scale (the pictures they draw from).
  private struct SpecKey: Hashable {
    var tokens: [String]
    var appearance: String
    var scale: CGFloat
  }

  private static var specs: [SpecKey: KeyStripSpec] = [:]

  /// A key's glyph as `BarKeycap` draws it (`KeyGlyph.face`): an SF Symbol at 10 pt semibold, else its word or
  /// character at 11 pt rounded medium; its picture and size.
  private static func glyph(_ token: String, ink: NSColor, appearance: NSAppearance, scale: CGFloat) -> (image: CGImage, size: CGSize)? {
    switch KeyGlyph.face(for: token) {
    case .symbol(let name):
      return SymbolImages.image(name, pointSize: 10, weight: .semibold, color: ink, appearance: appearance, scale: scale).map { (image: $0.image, size: $0.size) }
    case .text(let string):
      return BarKeycap.text(string, ink: ink, appearance: appearance, scale: scale)
    }
  }

  private static func spec(_ tokens: [String], appearance: NSAppearance, scale: CGFloat) -> KeyStripSpec {
    let key = SpecKey(tokens: tokens, appearance: appearance.name.rawValue, scale: scale)
    if let cached = specs[key] { return cached }
    let dark = ColorMath.isDark(appearance)
    let quietInk = NSColor.secondaryLabelColor
    let loudInk = NSColor.labelColor.opacity(0.85)
    var keys: [KeyStripSpec.Key] = []
    var shadows: [KeyStripShadow?] = []
    var lights: [CGImage?] = []
    for token in tokens {
      let quiet = glyph(token, ink: quietInk, appearance: appearance, scale: scale)
      let loud = glyph(token, ink: loudInk, appearance: appearance, scale: scale)
      let content = quiet?.size ?? loud?.size ?? .zero
      let top = CommandBarKeys.capSize(content)
      keys.append(.init(frame: CGRect(x: 0, y: 0, width: top.width, height: top.height + CommandBarKeys.travel), top: top,
                        quietGlyph: quiet?.image, emphasizedGlyph: loud?.image, glyphSize: content))
      if let slice = Emboss.shadowSlice(for: top, cornerRadius: 5, dark: dark, scale: scale) {
        let reach = KeyStripLayer.reach
        shadows.append(KeyStripShadow(
          image: slice.image, center: slice.center,
          size: CGSize(width: slice.stretchesAcross ? top.width + 2 * reach : CGFloat(slice.image.width) / scale,
                       height: slice.stretchesDown ? top.height + 2 * reach : CGFloat(slice.image.height) / scale)))
      } else {
        shadows.append(nil)
      }
      lights.append(Emboss.lightImage(size: top, cornerRadius: 5, dark: dark, scale: scale))
    }
    // As the layers place them: 4 pt apart, each centered on the strip's height.
    let height = keys.map { $0.frame.height }.max() ?? 0
    var x: CGFloat = 0
    for i in keys.indices {
      keys[i].frame.origin = CGPoint(x: x, y: (height - keys[i].frame.height) / 2)
      x += keys[i].frame.width + CommandBarKeys.spacing
    }
    let spec = KeyStripSpec(
      keys: keys, size: CGSize(width: max(0, x - CommandBarKeys.spacing), height: height), scale: scale, bleed: KeyStripLayer.reach,
      side: NSColor.black.withAlphaComponent(dark ? 0.4 : 0.14).cgColor,
      glassTop: NSColor.white.withAlphaComponent(dark ? 0.17 : 0.95).cgColor,
      glassBottom: NSColor.white.withAlphaComponent(dark ? 0.06 : 0.55).cgColor,
      rim: NSColor.labelColor.opacity(dark ? 0.1 : 0.08).cgColor(in: appearance),
      shadows: shadows, lights: lights)
    if specs.count >= 128 { specs.removeAll() }
    specs[key] = spec
    return spec
  }

  private func updateDrawn(_ tokens: [String], emphasized: Bool, pressed: Set<String>, tint: NSColor?, appearance: NSAppearance, scale: CGFloat) {
    let dark = ColorMath.isDark(appearance)
    let spec = Self.spec(tokens, appearance: appearance, scale: scale)
    let downs = tokens.map { pressed.contains($0) }
    // Tinted: the color through the glass of the pressed keys (kept while it fades out).
    let tintColor = tint.map { $0.opacity(dark ? 0.55 : 0.45).cgColor(in: appearance) }
    let key = StripKey(tokens: tokens, emphasized: emphasized, pressed: downs,
                       tint: tintColor.map { "\($0.components ?? [])" } ?? "", appearance: appearance.name.rawValue, scale: scale)
    let layer = strip ?? {
      let made = KeyStripLayer()
      self.layer.addSublayer(made)
      strip = made
      return made
    }()
    size = spec.size
    self.layer.bounds = CGRect(origin: .zero, size: size)
    let reach = KeyStripLayer.reach
    layer.frame = CGRect(x: -reach, y: -reach, width: size.width + 2 * reach, height: size.height + 2 * reach)
    layer.contentsScale = scale
    guard key != stripKey else { return }
    let shownBefore = layer.presentation().map { p in layer.from.mixed(to: layer.to, p.progress) } ?? layer.to
    let target = KeyStripState(presses: downs.map { $0 ? 1 : 0 }, tinted: downs.map { $0 && tintColor != nil ? 1 : 0 },
                                   emphasis: emphasized ? 1 : 0,
                                   tints: downs.indices.map { i in (downs[i] ? tintColor : nil) ?? (i < layer.to.tints.count ? layer.to.tints[i] : nil) })
    let rest = Self.rests[key] ?? {
      let drawn = KeyStripDrawing.render(spec, target)
      if Self.rests.count >= 256 { Self.rests.removeAll() }
      if let drawn { Self.rests[key] = drawn }
      return drawn
    }()
    // As `BarKeycap` and `DrawnBarKeys`: a press goes down and comes back up on its spring; a change of emphasis alone
    // (the highlight moving to another row) is instant.
    let animation: Animation? = stripPressed.map { $0 != downs } == true && stripKey?.tokens == tokens
      ? AnimationPolicy.app(.spring(response: 0.22, dampingFraction: 0.82)) : nil
    stripKey = key
    stripPressed = downs
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.spec = spec
    layer.from = animation == nil ? target : shownBefore
    layer.to = target
    layer.rest = rest
    layer.removeAnimation(forKey: "dew.press")
    layer.progress = 1
    layer.contents = rest
    CATransaction.commit()
    guard let animation else { return }
    let motion = animation.caAnimation(keyPath: "progress", in: layer)
    guard let basic = motion as? CABasicAnimation else { return }
    basic.fromValue = 0 as CGFloat
    basic.toValue = 1 as CGFloat
    LayerMotion.startsShown(basic)
    layer.add(basic, forKey: "dew.press")
    ShellPerfCounters.motion(basic.duration / Double(basic.speed == 0 ? 1 : basic.speed))
  }
}

extension LazySearch {
  /// A field chip (`ModifierChip`, `FieldTabHint` and their `ChipKeyLabel`): its key as a glass keycap, then its word
  /// (body medium, kerned 0.3, primary while down, else secondary) 7 pt after it; 8 pt each side and 4 above and below, on
  /// primary at 6 % hovered (r7; the hover on fastSnap). What Tab does is one ("⇥ Search YouTube", its key never down; a
  /// click does what Tab does), before ⌥ Replace and ⇧ Side Page. Held or locked the key is down and tinted; it
  /// never changes size. As it locks the key shakes (1.2, −1, 0.7, −0.4, 0 pt, 30 ms each, linear; not with Reduce Motion)
  /// and the trackpad ticks (`NSHapticFeedbackManager`, `.levelChange`). A click runs `action`; held, the chip shrinks to
  /// 98 % (`.modifier`), with the pointing hand.
  final class FieldKeyChip: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let keys = BarKeys()
    private let word = Label(labelWithString: "")
    private let hoverFill = StillLayer()
    private let press = PressBounce(scale: 0.98)
    /// The chips animate their hover (`.animationWrapper(.fastSnap, value: hovered)`).
    private let animatesHover: Bool
    private var hovered = false
    private var tracking: NSTrackingArea?
    private var pointer: Pointer?
    private var shownLocked: Bool?
    private var shaking = false

    init(animatesHover: Bool) {
      self.animatesHover = animatesHover
      super.init(frame: .zero)
      wantsLayer = true
      hoverFill.cornerRadius = 7
      hoverFill.cornerCurve = .continuous
      layer?.addSublayer(hoverFill)
      layer?.addSublayer(keys.layer)
      word.lineBreakMode = .byClipping
      // The button reads its words as its name: no text of their own.
      word.setAccessibilityElement(false)
      addSubview(word)
      pointer = Pointer(on: self)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      DewType.observe(self) { [weak self] in
        guard let self, let shown = self.shownWord else { return }
        self.setWord(shown.text, down: shown.down)
        self.needsLayout = true
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var fittingSize: NSSize {
      let w = word.intrinsicContentSize
      return NSSize(width: 8 + keys.size.width + 7 + (w.width - 4) + 8, height: 4 + max(keys.size.height, w.height) + 4)
    }

    /// The word as last shown, made again at a new Text size (`DewType.observe`).
    private var shownWord: (text: String, down: Bool)?

    private func setWord(_ text: String, down: Bool) {
      shownWord = (text, down)
      word.attributedStringValue = NSAttributedString(string: text, attributes: [
        .font: DewType.font(13, weight: .medium), .kern: 0.3,
        .foregroundColor: down ? NSColor.labelColor : NSColor.secondaryLabelColor,
      ])
    }

    func show(token: String, word text: String, down: Bool, tint: NSColor?, locked: Bool, appearance: NSAppearance, scale: CGFloat) {
      keys.update([token], emphasized: down, pressed: down ? [token] : [], tint: tint, appearance: appearance, scale: scale)
      setWord(text, down: down)
      setAccessibilityLabel(text)
      hoverFill.backgroundColor = NSColor.labelColor.opacity(hovered ? 0.06 : 0).cgColor(in: appearance)
      // `onChange(of: locked)`: only a change to locked, never the first showing.
      if let shown = shownLocked, !shown, locked { lockFeedback() }
      shownLocked = locked
      needsLayout = true
    }

    /// A modifier chip that doesn't apply here (Replace in ⌘K), keys drawn in one pass: its room only, nothing drawn,
    /// read or clicked (`ModifierChipRoom`; the caller hides it). Its state starts over, as a chip made anew.
    func showRoom(token: String, word text: String, appearance: NSAppearance, scale: CGFloat) {
      keys.reserve([token], appearance: appearance, scale: scale)
      setWord(text, down: false)
      shownLocked = nil
      needsLayout = true
    }

    /// Felt on a Force Touch trackpad, seen on the key.
    private func lockFeedback() {
      NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
      guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
      // `withAnimation(Motion.scaled(.linear(duration: 0.03))) { shake = x }` five times, `Motion.duration(0.03)` apart (not
      // gated by Allow Animations): keyTimes are shares, so the whole shake at the app's length.
      let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
      shake.values = [0, 1.2, -1.0, 0.7, -0.4, 0]
      shake.keyTimes = [0, 0.2, 0.4, 0.6, 0.8, 1]
      shake.duration = Motion.duration(0.15)
      keys.layer.add(shake, forKey: "dew.lockShake")
    }

    override func layout() {
      super.layout()
      hoverFill.frame = bounds
      let w = word.intrinsicContentSize
      keys.place(at: CGPoint(x: 8, y: (bounds.height - keys.size.height) / 2))
      word.frame = CGRect(x: 8 + keys.size.width + 7 - 2, y: (bounds.height - w.height) / 2, width: w.width, height: w.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    private func setHovered(_ on: Bool) {
      guard on != hovered else { return }
      hovered = on
      LayerMotion.replace(hoverFill, "backgroundColor", to: NSColor.labelColor.opacity(on ? 0.06 : 0).cgColor(in: effectiveAppearance),
                              animation: animatesHover ? AnimationPolicy.app(.fastSnap) : nil)
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { setHovered(false) }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { setHovered(false) }  // `cmdHover`'s `onDisappear`
    }
    override var isHidden: Bool { didSet { if isHidden { setHovered(false) } } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { press.down(self) }
    // Pointer action: none — a button
    override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      press.up(self)
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }

    /// The kept command bar opened again (`LazySearch.reopen`): what the last opening left in the chip goes, as for a
    /// new chip: no hover, its lock not yet shown (no shake for the first look), no shake under way, not held.
    func startOver() {
      if hovered {
        hovered = false
        LayerMotion.replace(hoverFill, "backgroundColor", to: NSColor.labelColor.opacity(0).cgColor(in: effectiveAppearance), animation: nil)
      }
      shownLocked = nil
      keys.layer.removeAnimation(forKey: "dew.lockShake")
      press.up(self)
    }
  }

  /// A mode in the field (`ModeChip`: Site Search, Commands, History, Agents, Ask Dew, an agent, an app, an extension's
  /// keyword): its icon (13 pt medium in 16 pt, r3 for an image) and name (15 pt medium, primary) 6 apart, 8 pt each side,
  /// 28 pt tall, on its tint at 22 % (32 % dark), r8 continuous, embossed. Hovered, it grows 16 pt to the right and an ✕
  /// (9 pt bold, secondary) slides in from 6 to 16 pt past the name, fading in, on a spring (response 0.26, damping
  /// 0.86; none with Reduce Motion). A click leaves the mode; "Leave <name>" ⌫ in its tooltip; the pointing hand.
  final class ModeChipView: NSView {
    /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only
    /// brings the window forward); a background test run's posted press is no such click (`ActivatingPress`).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
    private let remove: () -> Void
    /// The chip's width changed on its hover: the bar lays the header out again on `motion`.
    var resized: ((_ motion: Animation?) -> Void)?
    private let fill = StillLayer()
    private let emboss = Emboss()
    private let icon = StillLayer()
    private let label = Label(labelWithString: "")
    private let xmark = StillLayer()
    private var iconSize = CGSize.zero
    private var hasIcon = false
    private(set) var hovering = false
    private var tip: ToolTip?
    private var pointer: Pointer?
    private var tracking: NSTrackingArea?
    private var pendingMotion: Animation?
    private var name = ""

    init(app: AppState?, remove: @escaping () -> Void) {
      self.remove = remove
      super.init(frame: .zero)
      wantsLayer = true
      fill.cornerRadius = 8
      fill.cornerCurve = .continuous
      layer?.addSublayer(emboss.shadow)
      layer?.addSublayer(fill)
      layer?.addSublayer(emboss.light)
      layer?.addSublayer(icon)
      DewType.track(label, 15, weight: .medium)
      label.textColor = .labelColor
      label.lineBreakMode = .byClipping
      // The button reads its words as its name: no text of their own.
      label.setAccessibilityElement(false)
      addSubview(label)
      xmark.opacity = 0
      layer?.addSublayer(xmark)
      pointer = Pointer(on: self)
      tip = ToolTip(on: self, app: app, text: { [weak self] in
        guard let self, !self.name.isEmpty else { return "" }
        return "Leave \(self.name)"
      }, shortcut: { ["\u{7F}"] }, layer: .modal)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityIdentifier("lazySearch.modeChip")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var contentWidth: CGFloat {
      (hasIcon ? 16 + 6 : 0) + max(0, label.intrinsicContentSize.width - 4)
    }

    override var fittingSize: NSSize { NSSize(width: 8 + contentWidth + (hovering ? 16 : 0) + 8, height: DewType.height(28)) }

    func show(name: String, icon spec: IconSpec?, tint: NSColor, cache: CommandImageCache?, offline: Bool, appearance: NSAppearance, scale: CGFloat) {
      self.name = name
      label.stringValue = name
      setAccessibilityLabel(name)
      // Its tooltip as its VoiceOver help: the tip's own help follows app state, not this name (checked 27 Nov:
      // the chip had no help).
      setAccessibilityHelp(name.isEmpty ? nil : "Leave \(name)")
      let dark = ColorMath.isDark(appearance)
      fill.backgroundColor = tint.opacity(dark ? 0.32 : 0.22).cgColor(in: appearance)
      hasIcon = false
      if let spec, let drawn = IconGlyph.draw(spec, .init(color: .labelColor, fontSize: 13, weight: .medium, size: 16, height: 16, imageCornerRadius: 3),
                                                   cache: cache, offline: offline, appearance: appearance, scale: scale) {
        hasIcon = true
        icon.isHidden = false
        drawn.apply(to: icon)
        icon.contentsScale = scale
        iconSize = drawn.frame.size
        icon.bounds = CGRect(origin: .zero, size: drawn.frame.size)
        iconOrigin = drawn.frame.origin
      } else {
        icon.isHidden = true
      }
      if let image = SymbolImages.image("xmark", pointSize: 9, weight: .bold, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        image.apply(to: xmark)
        xmark.bounds = CGRect(origin: .zero, size: image.size)
      }
      needsLayout = true
    }

    private var iconOrigin = CGPoint.zero

    override func layout() {
      super.layout()
      let motion = pendingMotion
      pendingMotion = nil
      let dark = ColorMath.isDark(effectiveAppearance)
      LayerMotion.set(fill, frame: bounds, animation: motion, gated: false)
      emboss.update(rect: bounds, cornerRadius: 8, dark: dark, isOn: true)
      var x: CGFloat = 8
      if hasIcon {
        icon.frame = CGRect(origin: CGPoint(x: x + iconOrigin.x, y: (bounds.height - 16) / 2 + iconOrigin.y), size: iconSize)
        x += 16 + 6
      }
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: x - 2, y: (bounds.height - ls.height) / 2, width: ls.width, height: ls.height)
      // The ✕'s trailing edge on the content's, offset 16 hovered (6 at rest).
      let contentEnd = 8 + contentWidth
      let xs = xmark.bounds.size
      let xFrame = CGRect(x: contentEnd + (hovering ? 16 : 6) - xs.width, y: (bounds.height - xs.height) / 2, width: xs.width, height: xs.height)
      LayerMotion.set(xmark, frame: xFrame, animation: motion, gated: false)
      LayerMotion.set(xmark, "opacity", to: hovering ? 1 : 0, animation: motion, gated: false)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    private func setHovering(_ on: Bool) {
      guard on != hovering else { return }
      hovering = on
      // `withAnimation(reduceMotion ? nil : Motion.scaled(.spring(response: 0.26, dampingFraction: 0.86)))`: not gated by
      // Allow Animations, at the app's length.
      let motion: Animation? = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Motion.scaled(.spring(response: 0.26, dampingFraction: 0.86))
      pendingMotion = motion
      needsLayout = true
      resized?(motion)
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { setHovering(false) }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { remove() }
    }
    override func accessibilityPerformPress() -> Bool { remove(); return true }
  }

  /// "Duplicate ⌘⏎" on the highlighted row of an open page (`DuplicateHint`): "Duplicate" (12 pt, primary while ⌘ is held
  /// or under the pointer, else secondary), then ⌘ ⏎ as glass keycaps 8 pt after it, emphasized; held ⌘ presses its key
  /// in, tinted with the accent, as ⌥ and ⇧ do in their chips. 6 pt each side and 3 above and below, on primary at 6 %
  /// hovered (r7, at once); that fill hangs 6 pt past the word and keys each side (`.padding(.horizontal, -6)`), so the word
  /// lines up with the row's other hints. A click duplicates; held, it shrinks to 98 % (`.modifier`), with the pointing
  /// hand.
  final class RowDuplicateHint: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let keys = BarKeys()
    private let word = Label(labelWithString: "Duplicate")
    private let hoverFill = StillLayer()
    private let press = PressBounce(scale: 0.98)
    private var hovered = false
    private var active = false
    private var tracking: NSTrackingArea?
    private var pointer: Pointer?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      hoverFill.cornerRadius = 7
      hoverFill.cornerCurve = .continuous
      layer?.addSublayer(hoverFill)
      layer?.addSublayer(keys.layer)
      DewType.track(word, 12)
      word.lineBreakMode = .byClipping
      // The button reads its words as its name: no text of their own.
      word.setAccessibilityElement(false)
      addSubview(word)
      pointer = Pointer(on: self)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityLabel("Duplicate")
      setAccessibilityIdentifier("lazySearch.duplicate")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// What it takes up in the row: the word, 8 pt, the keys (the fill's 6 pt each side hang past it).
    var contentWidth: CGFloat { word.intrinsicContentSize.width - 4 + 8 + keys.size.width }

    override var fittingSize: NSSize {
      NSSize(width: 6 + contentWidth + 6, height: 3 + max(keys.size.height, word.intrinsicContentSize.height) + 3)
    }

    func show(active: Bool, accent: NSColor, appearance: NSAppearance, scale: CGFloat) {
      self.active = active
      keys.update(["command", "\r"], emphasized: true, pressed: active ? ["command"] : [], tint: active ? accent : nil, appearance: appearance,
                  scale: scale)
      restyle(appearance)
      needsLayout = true
    }

    private func restyle(_ appearance: NSAppearance) {
      word.textColor = active || hovered ? .labelColor : .secondaryLabelColor
      hoverFill.backgroundColor = NSColor.labelColor.opacity(hovered ? 0.06 : 0).cgColor(in: appearance)
    }

    override func layout() {
      super.layout()
      hoverFill.frame = bounds
      let w = word.intrinsicContentSize
      word.frame = CGRect(x: 6 - 2, y: (bounds.height - w.height) / 2, width: w.width, height: w.height)
      keys.place(at: CGPoint(x: 6 + w.width - 4 + 8, y: (bounds.height - keys.size.height) / 2))
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    /// `cmdHover`, no animation.
    private func setHovered(_ on: Bool) {
      guard on != hovered else { return }
      hovered = on
      restyle(effectiveAppearance)
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { setHovered(false) }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window == nil { setHovered(false) }  // `cmdHover`'s `onDisappear`
    }
    override var isHidden: Bool { didSet { if isHidden { setHovered(false) } } }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) { press.down(self) }
    // Pointer action: none — a button
    override func mouseDragged(with event: NSEvent) { press.dragged(event, in: self) }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      press.up(self)
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }

  /// Where a row's page is on Shelves (`ShelfPathChip`: "★ Recipes › Baking"), in the tag chip's shape: a star (8 pt
  /// bold) and the path (11 pt medium, cut at its head when short of room) 3 pt apart, both primary at 90 % on the
  /// highlighted row (75 % otherwise), 6 pt each side, 18 pt tall, on the accent at 20 % (32 % dark), r5 continuous,
  /// embossed. The row shows it after the tags, at 70 % unless highlighted.
  @MainActor
  final class RowShelfChip {
    let layer = StillLayer()
    private let fill = StillLayer()
    private let emboss = Emboss()
    private let star = StillLayer()
    private let text = StillLayer()
    private(set) var size = CGSize.zero

    init() {
      for sub in [emboss.shadow, fill, emboss.light, star, text] as [CALayer] { layer.addSublayer(sub) }
    }

    /// Draws the chip at most `maxWidth` wide and sizes `layer` (the caller places it); nil when even the star and a few
    /// letters don't fit.
    @discardableResult
    func update(path: String, selected: Bool, accent: NSColor, maxWidth: CGFloat, appearance: NSAppearance, scale: CGFloat) -> CGSize? {
      let dark = ColorMath.isDark(appearance)
      let ink = NSColor.labelColor.opacity(selected ? 0.9 : 0.75)
      let starImage = SymbolImages.image("star.fill", pointSize: DewType.icon(8), weight: .bold, color: ink, appearance: appearance, scale: scale)
      let starSize = starImage?.size ?? .zero
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingHead
      let attributed = NSAttributedString(string: path, attributes: [
        .font: DewType.font(11, weight: .medium), .foregroundColor: ink, .paragraphStyle: style,
      ])
      let measured = attributed.size()
      let fixed = 6 + starSize.width + 3 + 6
      let textWidth = min(ceil(measured.width), maxWidth - fixed)
      guard textWidth >= 20 || textWidth >= ceil(measured.width) else { return nil }
      let textSize = CGSize(width: max(0, textWidth), height: ceil(measured.height))
      size = CGSize(width: fixed + textSize.width, height: DewType.height(18))
      layer.bounds = CGRect(origin: .zero, size: size)
      let rect = layer.bounds
      Shapes.fill(fill, rect, radius: 5)
      fill.backgroundColor = accent.opacity(dark ? 0.32 : 0.2).cgColor(in: appearance)
      emboss.update(rect: rect, cornerRadius: 5, dark: dark, isOn: true)
      if let starImage {
        starImage.apply(to: star)
        star.frame = CGRect(x: 6, y: (size.height - starSize.height) / 2, width: starSize.width, height: starSize.height)
      } else {
        star.contents = nil
      }
      text.contents = Raster.draw(size: textSize, scale: scale, appearance: appearance, fill: true) {
        attributed.draw(in: CGRect(origin: .zero, size: textSize))  // `.byTruncatingHead` cuts it to the width
      }
      text.contentsScale = scale
      text.frame = CGRect(x: 6 + starSize.width + 3, y: (size.height - textSize.height) / 2, width: textSize.width, height: textSize.height)
      return size
    }

    /// Places the chip with its top left at `origin`, in its superlayer's (top-down) coordinates.
    func place(at origin: CGPoint) {
      layer.position = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
    }
  }

  /// The ✕ on the highlighted page row under the pointer (`RemoveSuggestionButton`): a 9 pt bold ✕, primary at 60 % (90 %
  /// hovered), on a 22 pt r6 continuous plate of primary at 8 % (16 % hovered); a click takes a saved page off Shelves (★
  /// Bookmarks), removes the page from history or closes the open page. Its tooltip, the pointing hand.
  final class PageRemoveButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let plate = StillLayer()
    private let glyph = StillLayer()
    private var hovering = false
    private var tracking: NSTrackingArea?
    private var pointer: Pointer?
    private var tip: ToolTip?
    private var help = ""
    private var shortcut: [String] = []

    init(app: AppState?) {
      super.init(frame: CGRect(x: 0, y: 0, width: 22, height: 22))
      wantsLayer = true
      plate.cornerRadius = 6
      plate.cornerCurve = .continuous
      layer?.addSublayer(plate)
      layer?.addSublayer(glyph)
      pointer = Pointer(on: self)
      tip = ToolTip(on: self, app: app, text: { [weak self] in self?.help ?? "" }, shortcut: { [weak self] in self?.shortcut ?? [] },
                        layer: .modal)
      setAccessibilityElement(true)
      setAccessibilityRole(.button)
      setAccessibilityIdentifier("lazySearch.removeSuggestion")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(help: String, shortcut: [String]) {
      self.help = help
      self.shortcut = shortcut
      setAccessibilityLabel(help)
      needsLayout = true
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      plate.frame = bounds
      plate.backgroundColor = NSColor.labelColor.opacity(hovering ? 0.16 : 0.08).cgColor(in: appearance)
      if let image = SymbolImages.image("xmark", pointSize: 9, weight: .bold, color: NSColor.labelColor.opacity(hovering ? 0.9 : 0.6),
                                       appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        image.apply(to: glyph)
        glyph.frame = CGRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                             width: image.size.width, height: image.size.height)
      }
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; needsLayout = true }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }
    override func accessibilityPerformPress() -> Bool { action?(); return true }
  }
}
