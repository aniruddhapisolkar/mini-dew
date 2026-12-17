import AppKit
import DewCore

/// A passkey in Settings › Passwords' list (`PasskeyRow`): its site's icon (20 pt), the site (body medium) over the
/// account (caption, gray), the key at the end; the accent at 40 % when picked, 24 % while hovered, r6.
@MainActor
final class PasskeyRow: NSView {
  private let passkey: Passkey
  private let isSelected: Bool
  private let action: () -> Void
  /// The theme's accent, set by the list (the port rule: `layout()` reads no palette).
  var accent: NSColor { didSet { if accent != oldValue { needsLayout = true } } }
  private let imageCache: CommandImageCache?
  private let icon = StillLayer()
  private let badge = StillLayer()
  private let site = Label(labelWithString: "")
  private let user = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The pointer came onto or off this row: Settings › Passwords' list reads the hover again from where it is
  /// (`ScrollHover`, shared with the logins' rows).
  var pointerCrossed: (() -> Void)?
  /// The row's key in the list's hover.
  var listKey: PasswordManager.ListKey { .passkey(passkey.id) }

  init(passkey: Passkey, isSelected: Bool, accent: NSColor, imageCache: CommandImageCache?, action: @escaping () -> Void) {
    self.passkey = passkey
    self.isSelected = isSelected
    self.action = action
    self.accent = accent
    self.imageCache = imageCache
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.cornerCurve = .continuous
    for l in [icon, badge] {
      l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(l)
    }
    DewType.track(site, 13, weight: .medium)
    site.stringValue = passkey.rpID
    site.lineBreakMode = .byTruncatingTail
    addSubview(site)
    DewType.track(user, 10)
    user.stringValue = passkey.accountName
    user.lineBreakMode = .byTruncatingTail
    addSubview(user)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel("Passkey for \(passkey.rpID), \(passkey.accountName)")
    ViewAnchors.tag(self, "passwords.passkey.\(passkey.rpID)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  var height: CGFloat { max(20, ceil(site.intrinsicContentSize.height) + ceil(user.intrinsicContentSize.height)) + 20 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    layer?.backgroundColor = accent.opacity((isSelected ? 1 : hovering ? 0.6 : 0) * 0.4).cgColor(in: appearance)
    let spec: IconSpec = URL(string: "https://\(passkey.rpID)").map { .favicon(page: $0, fallback: "person.badge.key.fill") }
      ?? .symbol("person.badge.key.fill")
    if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 13, size: 20, height: 20), cache: imageCache, offline: false,
                                      appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: 10, dy: (bounds.height - 20) / 2)
    }
    var end = bounds.width - 10
    if let g = SymbolImages.image("person.badge.key.fill", pointSize: 10, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      g.apply(to: badge)
      badge.frame = CGRect(x: end - g.size.width, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
      end = badge.frame.minX - 8
    }
    site.textColor = .labelColor
    user.textColor = .secondaryLabelColor
    let ss = site.intrinsicContentSize
    let us = user.intrinsicContentSize
    let x: CGFloat = 10 + 20 + 10
    let w = max(0, end - x + 4)
    let top = (bounds.height - ss.height - us.height) / 2
    site.frame = CGRect(x: x - 2, y: top, width: min(ss.width, w), height: ss.height)
    user.frame = CGRect(x: x - 2, y: top + ss.height, width: min(us.width, w), height: us.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// The hover look on or off: set by the list's hover, or by its own entry and exit out of a list.
  func setHover(_ on: Bool) {
    guard hovering != on else { return }
    hovering = on
    needsLayout = true
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(true) } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHover(false) } }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
}

/// A passkey's card (`PasskeyDetailView`): its site's icon (30 pt) and "site (account)" (headline); Username, Name (when
/// it differs), Created and Kept, each a row (5 × 8 pt in, r7, the background a step lighter at 70 %); the note; Delete
/// Passkey (→ "Delete permanently", the warning above it, and Cancel). 20 pt in, the panel's outline and shadow.
@MainActor
final class PasskeyDetail: NSView {
  private let system: PasswordsSystem
  private let passkey: Passkey
  private let onDeleted: () -> Void
  private var deleteIntention = false
  private let icon = StillLayer()
  private let heading = Label(labelWithString: "")
  private let note = WrapLabel(wrappingLabelWithString: "You sign in with this passkey and Touch ID. Dew never shows it.")
  private let warning = WrapLabel(wrappingLabelWithString: "")
  private var rows: [(symbol: String, chrome: CALayer, glyph: CALayer, title: Label, value: Label)] = []
  private var buttons: [StandardButton] = []
  var colors: PaletteColors { didSet { if colors != oldValue { needsLayout = true } } }
  private let imageCache: CommandImageCache?

  init(system: PasswordsSystem, passkey: Passkey, colors: PaletteColors, imageCache: CommandImageCache?,
       onDeleted: @escaping () -> Void) {
    self.system = system
    self.passkey = passkey
    self.colors = colors
    self.imageCache = imageCache
    self.onDeleted = onDeleted
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 10
    layer?.cornerCurve = .continuous
    layer?.borderWidth = 1
    layer?.shadowOpacity = 1
    layer?.shadowRadius = 10
    layer?.shadowOffset = Shadow.offset(down: 3, for: layer)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(heading, 13, weight: .semibold)
    heading.lineBreakMode = .byTruncatingTail
    heading.stringValue = "\(passkey.rpID) (\(passkey.accountName))"
    addSubview(heading)
    // The site is the header's; the rows are the account and where it's kept.
    var lines: [(String, String, String)] = [("Username", "person.fill", passkey.userName)]
    if !passkey.displayName.isEmpty, passkey.displayName != passkey.userName {
      lines.append(("Name", "person.text.rectangle", passkey.displayName))
    }
    lines.append(("Created", "calendar", passkey.created.formatted(date: .abbreviated, time: .omitted)))
    lines.append(("Kept", passkey.synced ? "icloud.fill" : "laptopcomputer", passkey.keptText))
    for (title, symbol, value) in lines {
      let chrome = StillLayer()
      chrome.cornerRadius = 7
      chrome.cornerCurve = .continuous
      layer?.addSublayer(chrome)
      let glyph = StillLayer()
      layer?.addSublayer(glyph)
      let t = Label(labelWithString: title)
      DewType.track(t, 13)
      addSubview(t)
      let v = Label(labelWithString: value.isEmpty ? "None" : value)
      DewType.track(v, 13)
      v.lineBreakMode = .byTruncatingTail
      v.isSelectable = true
      addSubview(v)
      rows.append((symbol, chrome, glyph, t, v))
    }
    DewType.track(note, 10)
    addSubview(note)
    DewType.track(warning, 10)
    warning.stringValue = "You'll need another way to sign in to \(passkey.rpID). The site still lists this passkey until you remove it there."
    addSubview(warning)
    rebuildButtons()
    ViewAnchors.tag(self, "passwords.passkey.detail")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func rebuildButtons() {
    for b in buttons { b.removeFromSuperview() }
    buttons = [button(deleteIntention ? "Delete permanently" : "Delete Passkey", color: .mildDanger) { [weak self] in self?.delete() }]
    if deleteIntention {
      buttons.append(button("Cancel", color: .secondaryLabelColor) { [weak self] in
        self?.deleteIntention = false
        self?.rebuildButtons()
      })
    }
    needsLayout = true
  }

  /// `.simple(color)`: the color at 30 %, 20 % while hovered; 10 × 8 pt in.
  private func button(_ title: String, color: NSColor, action: @escaping () -> Void) -> StandardButton {
    let b = StandardButton()
    let l = Label(labelWithString: title)
    DewType.track(l, 13)
    b.content.addSubview(l)
    b.color = color.opacity(0.3)
    b.hoveredColor = color.opacity(0.2)
    b.action = action
    b.setAccessibilityLabel(title)
    addSubview(b)
    return b
  }

  private func delete() {
    if deleteIntention {
      if system.deletePasskey(passkey) { onDeleted() }
    } else {
      deleteIntention = true
      rebuildButtons()
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    layer?.backgroundColor = colors.background.cgColor(in: appearance)
    layer?.borderColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
    layer?.shadowColor = NSColor.black.opacity(0.15).cgColor
    let inner = bounds.insetBy(dx: 20, dy: 20)
    var y = inner.minY
    let spec: IconSpec = URL(string: "https://\(passkey.rpID)").map { .favicon(page: $0, fallback: "person.badge.key.fill") }
      ?? .symbol("person.badge.key.fill")
    if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 20, size: 30, height: 30), cache: imageCache, offline: false,
                                      appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: inner.minX, dy: y + 1)
    }
    heading.textColor = .labelColor
    let hs = heading.intrinsicContentSize
    heading.frame = CGRect(x: inner.minX + 30 + 10 - 2, y: y + (32 - hs.height) / 2, width: min(hs.width, inner.width - 40 + 4), height: hs.height)
    y += 32 + 7 + 10
    // The rows, 6 pt apart: 8 × 6 pt in, the icon (18 pt), the title (80 pt, gray), the value.
    for row in rows {
      let th = max(16, ceil(row.value.intrinsicContentSize.height))
      let h = th + 10
      let chrome = CGRect(x: inner.minX, y: y, width: inner.width, height: h)
      row.chrome.frame = chrome
      row.chrome.backgroundColor = colors.background.highlighted(.low).opacity(0.7).cgColor(in: appearance)
      if let g = SymbolImages.image(row.symbol, pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        g.apply(to: row.glyph)
        row.glyph.frame = CGRect(x: chrome.minX + 8 + (18 - g.size.width) / 2, y: chrome.midY - g.size.height / 2,
                                 width: g.size.width, height: g.size.height)
      }
      row.title.textColor = .secondaryLabelColor
      let ts = row.title.intrinsicContentSize
      row.title.frame = CGRect(x: chrome.minX + 8 + 18 + 8 - 2, y: chrome.midY - ts.height / 2, width: 80, height: ts.height)
      row.value.textColor = .labelColor
      let vx = chrome.minX + 8 + 18 + 8 + 80 + 8
      row.value.frame = CGRect(x: vx - 2, y: chrome.midY - th / 2, width: max(0, chrome.maxX - 8 - vx + 4), height: th)
      y += h + 6
    }
    note.textColor = .secondaryLabelColor
    let ns = note.sizeThatFits(NSSize(width: inner.width + 4, height: .greatestFiniteMagnitude))
    note.frame = CGRect(x: inner.minX - 2, y: y + 4, width: inner.width + 4, height: ns.height)
    // The footer: Delete Passkey at the start, Cancel at the end; the warning 3 pt above them.
    var bh: CGFloat = 0
    for (index, b) in buttons.enumerated() {
      guard let l = b.content.subviews.first as? NSTextField else { continue }
      let ls = l.intrinsicContentSize
      let s = CGSize(width: ls.width - 4 + 20, height: ls.height + 16)
      bh = s.height
      let x = index == 0 ? inner.minX : inner.maxX - s.width
      b.frame = CGRect(x: x, y: inner.maxY - s.height, width: s.width, height: s.height)
      l.textColor = .labelColor
      l.frame = CGRect(x: 8, y: 8, width: ls.width, height: ls.height)
    }
    warning.textColor = NSColor.secondaryLabelColor.opacity(0.7)
    warning.alphaValue = deleteIntention ? 1 : 0
    let ws = warning.sizeThatFits(NSSize(width: inner.width + 4, height: .greatestFiniteMagnitude))
    warning.frame = CGRect(x: inner.minX - 2, y: inner.maxY - bh - 3 - ws.height, width: inner.width + 4, height: ws.height)
  }
}
