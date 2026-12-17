import AppKit
import DewCore

// MARK: - Drawing

@MainActor
enum ComposerDraw {
  /// A symbol in `layer`, centered in `box`.
  static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, in box: CGRect,
                     layer: CALayer, view: NSView) {
    let scale = view.window?.backingScaleFactor ?? 2
    guard let s = SymbolImages.image(name, pointSize: pointSize, weight: weight, color: color, appearance: view.effectiveAppearance,
                                    scale: scale) else {
      layer.contents = nil
      return
    }
    s.apply(to: layer)
    layer.frame = CGRect(origin: s.origin(centeredIn: box, scale: scale), size: s.size)
  }
}

// MARK: - Send and Stop

/// Send, and Stop in its place while an agent works with nothing typed (`ComposerSendButton`): a 28 pt squircle, the
/// accent's with something to send (a white arrow, 13 pt bold), a quiet gray without; Stop the primary at 85 % with a
/// stop square (11 pt bold) in white, black in dark. While the field's words are dictated (`recording`), the squircle is
/// the mild danger red with a white microphone. The Agents hub's composers, a chat's field box (`ChatFieldBox`: Ask Dew)
/// and a report's thread use it.
@MainActor
final class ComposerSendButton: NSView {
  /// The first click into a window that isn't key (or with Dew behind) presses it.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let shape = StillShapeLayer()
  private let glyph = StillLayer()
  private var tipView: ToolTip?
  private(set) var stops = false
  private(set) var enabled = false
  private(set) var recording = false
  private var tip = ""
  var action: (() -> Void)?
  /// Send's id (`ComposerSendButton.sendID`: an outside agent's thread keeps its field's `agents.outside.send`).
  var sendID = "agents.composer.send" {
    didSet { if sendID != oldValue { update(stops: stops, enabled: enabled, tip: tip, recording: recording) } }
  }
  /// Stop's id.
  var stopID = "agents.composer.stop" {
    didSet { if stopID != oldValue { update(stops: stops, enabled: enabled, tip: tip, recording: recording) } }
  }
  private var observation: StateObservation?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    shape.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(shape)
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(glyph)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    Pointer.button(self) { [weak self] in self.map { $0.enabled || $0.stops } ?? false }
    tipView = ToolTip(on: self, app: app, text: { [weak self] in self?.tip ?? "" }, side: .above)
    observation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in self?.needsLayout = true })
    update(stops: false, enabled: false, tip: "Send")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: 28, height: 28) }
  override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

  func update(stops: Bool, enabled: Bool, tip: String, recording: Bool = false) {
    let id = stops ? stopID : sendID
    if self.stops != stops || accessibilityIdentifier() != id {
      setAccessibilityIdentifier(id)
      ViewAnchors.tag(self, id)
    }
    self.stops = stops
    self.enabled = enabled
    self.recording = recording && !stops
    self.tip = tip
    setAccessibilityLabel(stops ? "Stop" : "Send")
    setAccessibilityEnabled(enabled || stops)
    Pointer.refresh(self)
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let box = CGRect(x: (bounds.width - 28) / 2, y: (bounds.height - 28) / 2, width: 28, height: 28)
    shape.frame = bounds
    shape.path = Shapes.continuous(box, radius: 8)
    let fill: NSColor = stops ? NSColor.labelColor.opacity(0.85) : recording ? .mildDanger : enabled ? app.palette.accent : NSColor.labelColor.opacity(0.08)
    shape.fillColor = fill.cgColor(in: appearance)
    let ink: NSColor = stops ? (dark ? .black : .white) : enabled || recording ? .white : .secondaryLabelColor
    let symbol = stops ? "stop.fill" : recording ? "mic.fill" : "arrow.up"
    ComposerDraw.symbol(symbol, pointSize: stops ? 11 : 13, weight: .bold, color: ink, in: box, layer: glyph, view: self)
    // Off, the button draws at half strength, the box and the arrow as one picture; dictating, it stays whole.
    let strength: Float = enabled || stops || recording ? 1 : 0.5
    if let layer, layer.opacity != strength {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.allowsGroupOpacity = true
      layer.opacity = strength
      CATransaction.commit()
    }
  }

  override func accessibilityPerformPress() -> Bool {
    guard enabled || stops else { return false }
    action?()
    return true
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard enabled || stops, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    action?()
  }
}
