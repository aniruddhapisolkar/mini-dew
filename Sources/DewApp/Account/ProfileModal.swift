import AppKit
import DewCore

/// `.profileView` ("Account information", Account/AccountModals.swift's `ProfileModalView`, in AppKit): the dialog card with
/// the name (or the email) as its title, "Signed up on …", the Email row (copyable, how you last signed in), and "Account
/// settings". Signed out it's the sign-in modal (`SignInModalView`: `SignInModal`).
@MainActor
enum ProfileModal {
  static func view(env: CommandEnvironment, app: AppState) -> NSView {
    guard let backend = env.backend, let profile = backend.account.profile, backend.account.isSignedIn else {
      env.backend?.signInAsk = nil  // a plain sign-in
      return SignInModal(app: app, env: env)
    }
    let row = AccountInfoRow(app: app, title: "Email", text: profile.email,
                                 subText: profile.signInMethod.map { "last signed in with " + $0.displayName })
    return PromptCard(app: app, title: profile.name.isEmpty ? profile.email : profile.name,
                          iconSpec: .symbol("person.crop.square.filled.and.at.rectangle.fill"),
                          text: profile.createdAt.map { "Signed up on \($0.formatted(date: .long, time: .omitted))" },
                          buttons: [PromptCard.Button(title: "Account settings", role: .mainAction) { [env] in
                            env.modals.present(.accountPreferences(.account))
                          }], content: VerticalStack([row], spacing: 10),
                          // `ModalDialogView`: no empty key row, so no 8 pt under the title ("Signed up on …" sat 8 px low).
                          keyRowAlways: false, identifier: "modal.profile")
  }
}

/// `AccountInfoRow(copyable: true)` at full size: its title (subheadline, rounded, gray at 60 %, 5 pt in) with the sub text
/// at the end (subheadline italic, gray at 40 %), 2 pt over the value: rounded body at 80 % and a clipboard at the end
/// (20 %, 40 % hovered), 5 pt in, on gray at 5 % (10 % hovered), r5; a click copies it (✓ for 1.5 s), "Copy" in a tooltip.
@MainActor
final class AccountInfoRow: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let title = Label(labelWithString: "")
  private let sub = Label(labelWithString: "")
  private let value = Label(labelWithString: "")
  private let fill = StillLayer()
  private let icon = StillLayer()
  private var hovering = false
  /// The hover as last laid out: only a change of it eases, on the fast snap.
  private var shownHovering: Bool?
  /// The clipboard's symbol as last laid out: a new one crossfades (on a hover change).
  private var shownSymbol: String?
  private var copied = false
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?

  init(app: AppState, title: String, text: String, subText: String?) {
    super.init(frame: .zero)
    wantsLayer = true
    // `.subheadline` (11 pt) rounded, its italic sub line, and the value rounded at 13: all following Text size.
    self.title.stringValue = title
    DewType.track(self.title, 11, design: .rounded)
    sub.stringValue = subText ?? ""
    sub.isHidden = subText == nil
    DewType.track(sub, 11, italic: true)
    value.stringValue = text
    DewType.track(value, 13, design: .rounded)
    value.lineBreakMode = .byTruncatingTail
    fill.cornerRadius = 5
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    layer?.addSublayer(icon)
    for view in [self.title, sub, value] { addSubview(view) }
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel("Copy \(text)")
    tip = ToolTip(on: self, app: app, text: { "Copy" })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var headerHeight: CGFloat { max(ceil(title.intrinsicContentSize.height), sub.isHidden ? 0 : ceil(sub.intrinsicContentSize.height)) }
  /// The copy field: as tall as its tallest piece, the value's line or the clipboard symbol (`.body.weight(.medium)`,
  /// taller than the line), 5 pt in above and below, its edges on whole pixels. Sized by the line alone (16 pt), it
  /// came out ~2 pt short.
  private var fieldHeight: CGFloat {
    let symbol = copied ? "checkmark" : hovering ? "clipboard.fill" : "clipboard"
    let scale = window?.backingScaleFactor ?? 2
    let glyph = SymbolImages.image(symbol, pointSize: 13, weight: .medium, color: .secondaryLabelColor, appearance: effectiveAppearance,
                                  scale: scale)?.size.height ?? 16
    return Pixel.round(max(ceil(value.intrinsicContentSize.height), glyph) + 10, scale: scale)
  }

  override var fittingSize: NSSize { NSSize(width: 260, height: headerHeight + 2 + fieldHeight) }

  private var copyField: CGRect { CGRect(x: 0, y: headerHeight + 2, width: bounds.width, height: fieldHeight) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let ts = title.intrinsicContentSize
    title.textColor = NSColor.secondaryLabelColor.opacity(0.6)
    title.frame = CGRect(x: 5 - 2, y: headerHeight - ceil(ts.height), width: ts.width, height: ceil(ts.height))
    if !sub.isHidden {
      sub.textColor = NSColor.secondaryLabelColor.opacity(0.4)
      let ss = sub.intrinsicContentSize
      sub.frame = CGRect(x: bounds.width - ss.width + 2, y: headerHeight - ceil(ss.height), width: ss.width, height: ceil(ss.height))
    }
    let field = copyField
    // Only when the hover changed: a theme switch or any other layout gives the new color at once (the ease is tied
    // to the hover alone), as does the first layout.
    let hoverChanged = shownHovering.map { $0 != hovering } ?? false
    shownHovering = hovering
    let motion = hoverChanged ? AnimationPolicy.app(.fastSnap) : nil
    fill.frame = field
    LayerMotion.replace(fill, "backgroundColor", to: NSColor.secondaryLabelColor.opacity(hovering ? 0.1 : 0.05).cgColor(in: appearance), animation: motion)
    var end = field.maxX - 5
    let symbol = copied ? "checkmark" : hovering ? "clipboard.fill" : "clipboard"
    if let g = SymbolImages.image(symbol, pointSize: 13, weight: .medium,
                                 color: .secondaryLabelColor, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      let opacity: CGFloat = hovering ? 0.4 : 0.2
      let icon = self.icon, right = end
      let place = {
        g.apply(to: icon)
        icon.frame = CGRect(x: right - g.size.width, y: field.midY - g.size.height / 2, width: g.size.width, height: g.size.height)
      }
      // The clipboard filling as it's hovered crossfades on the hover's fast snap (the still layer takes no implicit
      // fade); the same picture (the ✓) only moves its opacity.
      if let motion, let shown = shownSymbol, shown != symbol {
        LayerMotion.crossfade(icon, animation: motion) {
          place()
          icon.opacity = Float(opacity)
        }
      } else {
        place()
        LayerMotion.set(icon, "opacity", to: opacity, animation: motion)
      }
      shownSymbol = symbol
      end = icon.frame.minX - 5
    }
    value.textColor = NSColor.labelColor.opacity(0.8)
    let vs = value.intrinsicContentSize
    value.frame = CGRect(x: field.minX + 5 - 2, y: field.midY - vs.height / 2, width: min(vs.width, end - field.minX - 5 + 4), height: vs.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  private func setHover(_ event: NSEvent) {
    let on = copyField.contains(convert(event.locationInWindow, from: nil))
    guard on != hovering else { return }
    hovering = on
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { setHover(event) }
  // Pointer action: none — the hover look
  override func mouseMoved(with event: NSEvent) { setHover(event) }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; needsLayout = true }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard copyField.contains(convert(event.locationInWindow, from: nil)) else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value.stringValue, forType: .string)
    copied = true
    needsLayout = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      self?.copied = false
      self?.needsLayout = true
    }
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(copyField, cursor: .pointingHand)
  }
}
