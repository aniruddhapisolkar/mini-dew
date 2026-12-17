import AppKit
import DewCore

/// The one close button (design rule K25): `xmark` 12 pt semibold in the secondary color, centered in a 24 × 24
/// squircle at radius 6, with a plate of primary 8 % hovered and 14 % pressed; VoiceOver's "Close", and a "Close"
/// tooltip. It goes at the top right inside a surface's padding, on its title's line (`side` square). Settings' window
/// and a wide dialog's ✕ (`WideDialog.onClose`) use it; `plate: false` is the Settings sheets' bare ✕ (on the right of
/// its box, no plate), kept as it was until they move onto the plate.
@MainActor
final class DewCloseButton: NSView {
  /// Its square, in points.
  static let side: CGFloat = 24
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  var action: (() -> Void)?
  private let glyph = StillLayer()
  private var tip: ToolTip?
  /// Design rule K25's plate (primary 8 % hovered, 14 % pressed, r6) with the × centered in its 24 pt box: the Settings
  /// window's ✕. Off (the sheets'), the × sits on the box's right with no plate, as before.
  private let showsPlate: Bool
  private let plate = StillLayer()
  private var hovering = false
  private var tracking: NSTrackingArea?

  init(identifier: String, plate: Bool = true) {
    showsPlate = plate
    super.init(frame: .zero)
    wantsLayer = true
    self.plate.cornerRadius = 6
    self.plate.cornerCurve = .continuous
    self.plate.actions = ["backgroundColor": NSNull(), "frame": NSNull()]
    if plate { layer?.addSublayer(self.plate) }
    glyph.actions = ["contents": NSNull(), "frame": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    setAccessibilityLabel("Close")
    setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(self, identifier)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil, tip == nil, let app = (NSApp.delegate as? AppDelegate)?.appState {
      tip = ToolTip(on: self, app: app, text: { "Close" })
    }
  }

  override func layout() {
    super.layout()
    if let image = SymbolImages.image("xmark", pointSize: 12, weight: .semibold, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                     scale: window?.backingScaleFactor ?? 2) {
      image.apply(to: glyph)
      let x = showsPlate ? (bounds.width - image.size.width) / 2 : bounds.width - image.size.width
      glyph.frame = CGRect(x: x, y: (bounds.height - image.size.height) / 2, width: image.size.width, height: image.size.height)
    }
    if showsPlate {
      plate.frame = bounds
      plate.backgroundColor = NSColor.labelColor.opacity(pressed ? 0.14 : hovering ? 0.08 : 0).cgColor(in: effectiveAppearance)
    }
  }

  /// The press began here: only then does the release act (a button's click).
  private var pressed = false { didSet { if showsPlate { needsLayout = true } } }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    guard showsPlate else { return }
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover plate
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover plate
  override func mouseEntered(with event: NSEvent) { hovering = true; if showsPlate { needsLayout = true } }
  // Pointer action: none — the hover plate
  override func mouseExited(with event: NSEvent) { hovering = false; if showsPlate { needsLayout = true } }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { pressed = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    defer { pressed = false }
    if pressed, bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
  }
  override func accessibilityPerformPress() -> Bool { action?(); return action != nil }
}
