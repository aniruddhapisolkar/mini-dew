import AppKit
import DewCore

/// `ContentNavigationButton`, the one
/// button the content area's pages and bars use: an optional symbol (20 × 15, 4 pt before the title) and a 12 pt medium
/// title on one line, 8 pt in (6 in a modal or bar, 10 bloated), in 7 pt continuous corners, centered across its width when
/// it fills its space.
/// - main / main-alt: the accent (the side's), the title in the background color.
/// - cancel: secondary on the background (a step lighter in a modal); cancel on a color: secondary on that color a step
///   lighter.
/// - plain filled: the title in the background color on the color (secondary at 30 %).
/// With `keys` (design rule K4), its shortcut as plain glyphs at its trailing end, `keysGap` after the title's room, in the
/// title's color at 50 % (all of it hovered), as a dialog button's keys (`PromptCard`'s `layoutCaps`); the same width
/// kept free before the title, so the title stays centered (on buttons stacked in a column too, design rule K3).
/// Hovered, a step lighter (secondary at 50 %). Pressed, it shrinks to 98 % on an interactive spring and springs back
/// (response 0.2, damping 0.3) when let go (`ContentBouncyPrimitiveButtonStyle`); a click acts 0.15 s after it's let go
/// (a click before then moves it on).
@MainActor
final class ContentNavigationButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  enum Style {
    case main, mainAlt, cancel
    /// `cancel` on a surface of this color rather than the frame's.
    case cancelOn(NSColor)
    case plainFilled(NSColor)
  }

  private let app: AppState
  var style: Style { didSet { needsLayout = true } }
  private let icon: String?
  private let inModal: Bool
  private let bloated: Bool
  /// Its shortcut's keys (`Keycap` tokens: "return"), shown after its title; none by default.
  private let keys: [String]
  private var keyLayers: [CALayer] = []
  private let label = Label(labelWithString: "")
  private let glyph = StillLayer()
  var action: (() -> Void)?
  private var hovering = false
  private var tracking: NSTrackingArea?
  private let press = PressBounce(scale: 0.98)
  private var pending: DispatchWorkItem?
  /// The palette's colors it's drawn in, read outside layout; a change lays it out again (it followed the palette only
  /// when something else laid it out).
  private var colors = Colors(accent: .clear, accentAlt: .clear, background: .clear)
  private var observation: StateObservation?

  private struct Colors: Equatable {
    var accent: NSColor
    var accentAlt: NSColor
    var background: NSColor
  }

  init(app: AppState, title: String, icon: String? = nil, style: Style, inModal: Bool = false, bloated: Bool = false,
       keys: [String] = []) {
    self.app = app
    self.style = style
    self.icon = icon
    self.keys = keys
    self.inModal = inModal
    self.bloated = bloated
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 7
    layer?.cornerCurve = .continuous
    DewType.track(label, 12, weight: .medium)
    label.lineBreakMode = .byTruncatingTail
    label.stringValue = title
    addSubview(label)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel(title)
    Pointer.button(self)
    observation = StateObservation(value: { [weak self] in self?.readColors() }, changed: { [weak self] _ in
      guard let self else { return }
      self.colors = self.readColors()
      self.needsLayout = true
    })
    colors = readColors()
  }

  private func readColors() -> Colors {
    Colors(accent: app.palette.accent, accentAlt: app.palette.accentAlt, background: app.palette.background)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// A button to VoiceOver, named by its words: its title isn't a text of its own.
  override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }

  override var isFlipped: Bool { true }

  private var padding: CGFloat { bloated ? 10 : inModal ? 6 : 8 }

  /// Its size not filling its space (the label's intrinsic size carries 2 pt of padding each side); with keys, their
  /// room after the title and the same before it.
  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    let iconWidth: CGFloat = icon == nil ? 0 : 20 + 4
    let height = max(ceil(s.height), icon == nil ? 0 : 15)
    let keysRoom = drawnKeys(color: .labelColor).map { 2 * (Self.keysGap + ceil($0.layout.width)) } ?? 0
    return NSSize(width: iconWidth + ceil(s.width - 4) + padding * 2 + keysRoom, height: height + padding * 2)
  }

  /// The gap between the title and its keys.
  static let keysGap: CGFloat = 6

  /// Its keys as one line of plain glyphs at the title's size (`Keycap.textLine`), nil without keys.
  private func drawnKeys(color: NSColor) -> Keycap.Drawn? {
    guard !keys.isEmpty else { return nil }
    // text-size: the keys are a keycap's glyphs, which keep their size (`Keycap.textLine`: 72 % of `size`).
    return Keycap.textLine(ShortcutModifiers.menuOrdered(keys), size: 12 / 0.72, ink: color, appearance: effectiveAppearance,
                           scale: window?.backingScaleFactor ?? 2)
  }

  private func colors(appearance: NSAppearance) -> (background: NSColor, text: NSColor) {
    let palette = colors
    let hover: HighlightAmount? = hovering ? .low : nil
    switch style {
    case .main: return (palette.accent.highlighted(hover), palette.background)
    case .mainAlt: return (palette.accentAlt.highlighted(hover), palette.background)
    case .cancel:
      return (inModal ? palette.background.highlighted(.low).highlighted(hover) : palette.background, .secondaryLabelColor)
    case .cancelOn(let color): return (color.highlighted(.low).highlighted(hover), .secondaryLabelColor)
    case .plainFilled(let color):
      let fill = color == .secondaryLabelColor ? color.withAlphaComponent(hovering ? 0.5 : 0.3) : color.highlighted(hover)
      return (fill, palette.background)
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let c = colors(appearance: appearance)
    layer?.backgroundColor = c.background.cgColor(in: appearance)
    label.textColor = c.text
    let s = label.intrinsicContentSize
    // With keys, the title keeps clear of them and of the same room before it.
    let keysRoom = drawnKeys(color: c.text).map { 2 * (Self.keysGap + ceil($0.layout.width)) } ?? 0
    let textWidth = min(s.width, max(0, bounds.width - padding * 2 + 4 - keysRoom))
    var iconWidth: CGFloat = 0
    if let icon, let drawn = SymbolImages.image(icon, pointSize: 12, color: c.text, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      iconWidth = 20 + 4
      glyph.isHidden = false
      drawn.apply(to: glyph)
      glyph.contentsGravity = .center
      let x = ((bounds.width - iconWidth - (textWidth - 4)) / 2).rounded()
      glyph.frame = CGRect(x: x, y: ((bounds.height - 15) / 2).rounded(), width: 20, height: 15)
    } else {
      glyph.isHidden = true
    }
    let x = ((bounds.width - iconWidth - (textWidth - 4)) / 2).rounded() + iconWidth - 2
    label.frame = CGRect(x: x, y: (bounds.height - s.height) / 2, width: textWidth, height: s.height)
    layoutKeys(color: c.text)
  }

  /// Its keys at its trailing end, `padding` in, on the title's middle.
  private func layoutKeys(color: NSColor) {
    for layer in keyLayers { layer.removeFromSuperlayer() }
    keyLayers = []
    let ink = color.withAlphaComponent(color.alphaComponent * (hovering ? 1 : 0.5))
    guard let host = layer, let drawn = drawnKeys(color: ink) else { return }
    let scale = window?.backingScaleFactor ?? 2
    Keycap.place([drawn], in: &keyLayers, parent: host, x: bounds.width - padding - drawn.layout.width, midY: bounds.height / 2,
                 scale: scale)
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

  // Pressed while held, wherever the pointer goes (`onLongPressGesture(maximumDistance: .infinity)`); a click is a let-go
  // on it.
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { press.down(self) }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    press.up(self)
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    trigger()
  }

  private func trigger() {
    pending?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.pending = nil
      self?.action?()
    }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
  }

  override func accessibilityPerformPress() -> Bool { action?(); return true }
}
