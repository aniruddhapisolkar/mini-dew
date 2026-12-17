import AppKit
import DewCore

/// `SettingsButton` by hand, for rows the kit doesn't make (13 pt, 24 pt tall at r6 and the pop-ups' fill,
/// `Settings.buttonFill`; a prominent one the main action, `SettingsMainButton`), as the kit's `.button` control.
@MainActor
enum SettingsButton {
  static func make(app: AppState, title: String, prominent: Bool = false, id: String? = nil, action: @escaping () -> Void) -> StandardButton {
    let button = prominent ? SettingsMainButton() : StandardButton()
    // The pop-ups' height and corner (24 pt, r6), so every control at a row's end is one size.
    button.radius = 6
    let label = Label(labelWithString: title)
    label.font = Settings.titleFont
    button.content.addSubview(label)
    if let main = button as? SettingsMainButton {
      main.tint(accent: app.palette.accent, background: app.palette.background, onAccent: HintInk.onAccentFill(app.palette))
    } else {
      button.color = Settings.buttonFill
      button.hoveredColor = Settings.buttonHoverFill
    }
    button.action = action
    button.setAccessibilityLabel(title)
    let identifier = "preferences.button.\(id ?? title)"
    button.setAccessibilityIdentifier(identifier)
    ViewAnchors.tag(button, identifier)
    return button
  }

  static func size(_ button: StandardButton) -> CGSize {
    guard let label = button.content.subviews.first as? NSTextField else { return .zero }
    let s = label.intrinsicContentSize
    // At least 88 pt wide, so the buttons down a page start on one edge (Configure, Manage, Reset, Delete).
    return CGSize(width: max(88, s.width - 4 + 8 + 20), height: max(24, s.height + 8))
  }

  /// Sized and placed at `origin`, its words centered.
  static func place(_ button: StandardButton, at origin: CGPoint) {
    let s = size(button)
    button.frame = CGRect(origin: origin, size: s)
    if let label = button.content.subviews.first as? NSTextField {
      let ls = label.intrinsicContentSize
      label.frame = CGRect(x: (s.width - ls.width) / 2, y: (s.height - ls.height) / 2, width: ls.width, height: ls.height)
    }
  }
}

/// A Settings row's main action (a prominent `.button`: Sign in, Update Dew), as a modal's main action button
/// (`PromptCard.ActionButton`, design rules K7 and G14): the accent's fill on the raised key (`ModalKeyFace`),
/// a step lighter hovered, its words 13 pt semibold in the window's background color (`ActionColors`, `.mainAction`);
/// pressed, the key goes flat, no shrink. The row's size: 24 pt tall, so it lines up with the buttons beside it (r8).
@MainActor
final class SettingsMainButton: StandardButton {
  private let face = ModalKeyFace()
  private var colors: (fill: NSColor, hovered: NSColor, ink: NSColor) = (.clear, .clear, .labelColor)

  override init(frame: NSRect) {
    super.init(frame: frame)
    scaleAmount = nil
    // The key draws the fill: the button's own layer stays clear in every state.
    color = .clear
    hoveredColor = .clear
    pressedColor = .clear
    addSubview(face, positioned: .below, relativeTo: content)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Unclipped: the key's shadow and side reach past the button (`ModalKeyFace`'s note).
  override var clipsToBounds: Bool { get { false } set {} }

  /// The theme's accent and the window's background: the fill, its hovered step and the words' color.
  func tint(accent: NSColor, background: NSColor, onAccent: NSColor? = nil) {
    let role = ActionColors.colors(for: .mainAction, background: background, accent: accent, onAccent: onAccent)
    colors = (role.fill, role.hovered, role.ink)
    // Its words semibold before it's measured (the row sizes it from its label), in the role's ink.
    for case let label as NSTextField in content.subviews {
      DewType.track(label, 13, weight: .semibold)
      label.textColor = role.ink
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    layer?.masksToBounds = false
    layer?.backgroundColor = nil
    face.frame = bounds
    face.fill = hovering ? colors.hovered : colors.fill
    for case let label as NSTextField in content.subviews { label.textColor = colors.ink }
  }

  override func hoverChanged() { needsLayout = true }

  // Pointer action: none — a button (pressed, the key goes flat)
  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)
    face.pressed = isEnabled
  }

  // Pointer action: none — a button
  override func mouseDragged(with event: NSEvent) {
    super.mouseDragged(with: event)
    face.pressed = isEnabled && bounds.contains(convert(event.locationInWindow, from: nil))
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    face.pressed = false
    super.mouseUp(with: event)
  }
}
