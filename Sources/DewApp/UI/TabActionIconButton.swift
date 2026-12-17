import AppKit
import DewCore

/// `.buttonStyle(.tabAction)` (`TabActionButtonStyle(.icon, verticalPadding: 5)`): the glyph at 13 pt in primary at
/// 60 %, the button at 85 % (all of it hovered), 5 pt above and below, an icon's width (`Metrics.leftIconWidth`), primary
/// at 8 % behind it hovered in the tab actions' corner, easing over 0.1 s; the whole box takes the click. Made with
/// words (`init(title:)`), it's `.tabText`: the words at 12 pt in the same color, 6 pt in at the sides, the same hover.
@MainActor
final class TabActionIconButton: NSView {
  /// To VoiceOver as a button: enabled, its words its name, not elements of their own.
  override func isAccessibilityEnabled() -> Bool { true }
  override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  /// No name set: AppKit's description of the symbol, in title case.
  override func accessibilityLabel() -> String? {
    if let label = super.accessibilityLabel(), !label.isEmpty { return label }
    if let words { return words.stringValue }
    return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.accessibilityDescription?.capitalized
  }
  private let symbol: String
  /// `.tabText`'s words, in place of the glyph.
  private let words: NSTextField?
  private let pointSize: CGFloat
  /// For adjacent icons, fit the visible strokes to the same square and give each button a square hover plate.
  private let fitsInk: Bool
  private let glyph = StillLayer()
  private let fill = StillLayer()
  var action: (() -> Void)?
  /// Off: it takes no clicks (`.allowsHitTesting(false)`, a Copy shown only under the pointer).
  var takesClicks = true
  /// An opacity of its own over its hover's (a Copy that fades with its row's hover); 1 by default.
  private var outerOpacity: CGFloat = 1
  private var hovering = false
  /// The hover the last layout showed: its fill eases only when the hover changed.
  private var shownHovering: Bool?
  private var tracking: NSTrackingArea?

  init(symbol: String, pointSize: CGFloat = 13, fitsInk: Bool = false) {
    self.fitsInk = fitsInk
    self.symbol = symbol
    self.pointSize = pointSize
    words = nil
    super.init(frame: .zero)
    setUp()
  }

  /// `.tabText`: a text action in a row (the design rules' button picker), its words its name.
  init(title: String) {
    fitsInk = false
    symbol = ""
    pointSize = 13
    let label = Label(labelWithString: title)
    DewType.track(label, 12)
    // Words need more than an icon's 3:1 (design rule C10): primary at 80 %, at full opacity (70 % measured 4.2:1 on a
    // light card's lavender glass; 80 % clears 4.5:1 there and in dark).
    label.textColor = NSColor.labelColor.opacity(0.8)
    words = label
    super.init(frame: .zero)
    setUp()
    layer?.opacity = 1
    addSubview(label)
  }

  /// At rest: an icon at 85 % (the style's), words at full (their ink is what's quiet).
  private var restOpacity: CGFloat { words == nil ? 0.85 : 1 }

  private func setUp() {
    wantsLayer = true
    fill.cornerRadius = Metrics.tabActionCornerRadius
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    layer?.opacity = 0.85
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var rendered: SymbolImages.Rendered? {
    SymbolImages.image(symbol, pointSize: pointSize, weight: .regular, color: NSColor.labelColor.opacity(0.6),
                      appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
  }

  override var fittingSize: NSSize {
    if let words {
      let s = words.intrinsicContentSize
      return NSSize(width: ceil(s.width) + 12 - 4, height: ceil(s.height) + 10)
    }
    if fitsInk { return NSSize(width: Metrics.leftIconWidth, height: Metrics.leftIconWidth) }
    return NSSize(width: Metrics.leftIconWidth, height: ceil((rendered?.size.height ?? pointSize) + 10))
  }

  override func layout() {
    super.layout()
    fill.frame = bounds
    if let words {
      let s = words.intrinsicContentSize
      words.frame = CGRect(x: 4, y: ((bounds.height - s.height) / 2).rounded(), width: bounds.width - 8 + 4, height: s.height)
    } else if fitsInk, let (r, ink) = SymbolImages.fitted(symbol, pointSize: pointSize, in: CGSize(width: pointSize, height: pointSize),
                                                        color: NSColor.labelColor.opacity(0.6), appearance: effectiveAppearance,
                                                        scale: window?.backingScaleFactor ?? 2) {
      r.apply(to: glyph)
      let origin = CGPoint(x: bounds.midX - ink.midX, y: bounds.midY - ink.midY)
      glyph.frame = Pixel.origin(CGRect(origin: origin, size: r.size), scale: r.scale)
    } else if let r = rendered {
      glyph.contents = r.image
      glyph.contentsScale = r.scale
      glyph.frame = CGRect(x: (bounds.width - r.size.width) / 2, y: (bounds.height - r.size.height) / 2, width: r.size.width, height: r.size.height)
    }
    // Eases only when the hover changed; a theme switch changes it at once.
    let changed = shownHovering.map { $0 != hovering } ?? false
    shownHovering = hovering
    let motion = changed ? AnimationPolicy.app(.easeInOut(duration: 0.1)) : nil
    LayerMotion.replace(fill, "backgroundColor", to: NSColor.labelColor.opacity(hovering ? 0.08 : 0).cgColor(in: effectiveAppearance),
                            animation: motion)
    LayerMotion.set(layer!, "opacity", to: (hovering ? 1 : restOpacity) * outerOpacity, animation: motion)
  }

  /// Fades the whole button to `opacity` (its hover's 85 % / 100 % on top of it).
  func fadeTo(_ opacity: CGFloat, animation: Animation?) {
    outerOpacity = opacity / restOpacity
    LayerMotion.set(layer!, "opacity", to: (hovering ? 1 : restOpacity) * outerOpacity, animation: animation)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { takesClicks ? super.hitTest(point) : nil }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { guard !isInLeavingSideCard else { return }; hovering = true; needsLayout = true }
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
