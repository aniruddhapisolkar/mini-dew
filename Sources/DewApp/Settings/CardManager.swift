import AppKit
import DewCore

/// The saved cards (Autofill/Views/CardManagerView.swift's `CardManagerView`, in AppKit): locked until Touch ID or the
/// Mac's password ("Cards are locked"), then a caption line ("Filled at checkout after Touch ID…") and New over the list
/// ("Saved cards", pinned) and, once one is picked or a new one started, its card (400 pt) sliding in from the right:
/// Number (•••• last four until Edit), Name on card, Expiry beside Nickname, with copy buttons, Edit / Save / Cancel and
/// Delete (→ "Delete permanently").
///
/// Tooltips: New card; each field's name on its icon (or on its words without one), "Copy …" on its copy button.
@MainActor
final class CardManager: NSView {
  private let app: AppState
  private let system: AutofillSystem
  /// Settings › Passwords & AutoFill's one unlock, shared with the passwords (`PasswordsSystem.managerUnlock`).
  private var locked = true
  private var authenticating = false
  private let lockView: PasswordsLock
  private let activityWatch = ManagerActivityWatch()
  private var unlockObservation: StateObservation?
  private let caption = WrapLabel(wrappingLabelWithString: "Filled at checkout after Touch ID. On this Mac only; security codes are never saved.")
  private let newButton = StandardButton()
  private var newTip: ToolTip?
  private let newGlyph = StillLayer()
  /// Flipped, as its frames are laid out top-down (a plain view put the header at the card's bottom, under the list).
  private let card = PasswordsFlipped()
  private let listScroll = NSScrollView()
  private let listColumn = SettingsPage.Flipped()
  private let header = Label(labelWithString: "Saved cards")
  /// The card's raised glass (one up from Settings' panel), and the + square's emboss (behind the button, so its hover
  /// shows).
  private lazy var cardGlass = SettingsRaisedCard(app: app)
  /// The hairline under the pinned header (design rule G12: no raised part inside the card).
  private let headerLine = StillLayer()
  private let newGlass = SettingsEmbossFace()
  /// The view holding `headerLine`, stacked under the header.
  private let headerBack = PasswordsHeaderBack()
  private let empty = WrapLabel(wrappingLabelWithString: "No saved cards yet. Dew offers to save one when you pay with a card, or add one with +.")
  private var rows: [AddressRow] = []
  /// The card row under the pointer, by card, read again as the list scrolls under a still pointer (`ScrollHover`).
  private lazy var hover: ScrollHover<UUID> = ScrollHover(listScroll, row: { [weak self] sample in
    sample.row(in: self?.rows ?? [])?.listKey
  }, changed: { [weak self] old, new in
    for row in self?.rows ?? [] where row.listKey == old || row.listKey == new { row.setHover(row.listKey == new) }
  })
  /// The cards `rows` were drawn from.
  private var listed: [SavedCard] = []
  private var selection: UUID?
  private var creating = false
  private var detail: CardDetail?
  private var observation: StateObservation?
  /// The theme's colors, read by `paletteObservation`, not in `layout()`; its rows and card get them from here.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState, system: AutofillSystem) {
    self.app = app
    self.system = system
    colors = PaletteColors(app.palette)
    lockView = PasswordsLock(app: app, symbol: "creditcard.fill", title: "Cards are locked", items: "cards")
    super.init(frame: .zero)
    wantsLayer = true
    newTip = ToolTip(on: newButton, app: app, text: { "New card" })
    lockView.unlock = { [weak self] in self?.unlock() }
    lockView.reason = "access your saved cards"
    lockView.authenticator = { [weak system] in system?.passwords?.authenticator }
    lockView.touchIDUnlocked = { [weak self] in self?.unlockedByTouchID() }
    addSubview(lockView)
    DewType.track(caption, 11)
    addSubview(caption)
    newButton.hoveredColor = NSColor.labelColor.opacity(0.06)
    newButton.content.wantsLayer = true
    newButton.content.layer?.addSublayer(newGlyph)
    newButton.action = { [weak self] in self?.startNew() }
    newButton.setAccessibilityLabel("New card")
    addSubview(newButton)
    card.wantsLayer = true
    card.layer?.cornerRadius = 10
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    addSubview(card)
    // Beside the card, under it, not in it: the card clips its list, which cut the glass's emboss shadow.
    addSubview(cardGlass, positioned: .below, relativeTo: card)
    // No shrink on the press: its emboss lies beside it and can't shrink with it.
    newButton.scaleAmount = nil
    addSubview(newGlass, positioned: .below, relativeTo: newButton)
    listScroll.drawsBackground = false
    listScroll.hasVerticalScroller = false
    listScroll.documentView = listColumn
    card.addSubview(listScroll)
    _ = hover
    DewType.track(empty, 13)
    listColumn.addSubview(empty)
    DewType.track(header, 15, weight: .semibold)
    card.addSubview(header)
    headerBack.wantsLayer = true
    headerBack.layer?.addSublayer(headerLine)
    card.addSubview(headerBack, positioned: .below, relativeTo: header)
    observation = StateObservation(value: { [weak self] in self?.system.controller.revision }, changed: { [weak self] _ in
      guard let self else { return }
      if let s = self.selection, !self.all.contains(where: { $0.id == s }) {
        self.selection = nil
        self.close()
      }
      // A read that found the same cards (each unlock reads afresh) keeps the rows: drawing them again under a click
      // that had started lost it.
      guard self.all != self.listed else { return }
      self.rebuildList()
    })
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      for row in self.rows { row.accent = colors.accent }
      self.detail?.colors = colors
      self.needsLayout = true
    }
    activityWatch.activity = { [weak system] in system?.passwords?.managerActivity() }
    addSubview(activityWatch)
    // The shared unlock expired (5 idle minutes, sleep, a locked screen) or the passwords' opened it: show the lock or
    // the list.
    unlockObservation = StateObservation(value: { [weak system] in system?.passwords?.managerUnlocked }, changed: { [weak self] _ in
      guard let self else { return }
      self.locked = self.system.passwords?.managerUnlocked != true
      self.showLocked()
    })
    rebuildList()
    locked = system.passwords?.managerOpensUnlocked() != true
    // Opened locked: Touch ID waits in the lock, or (where it can't) the sheet asks at once.
    if locked { lockView.promptsOnFirstShow = true } else { system.passwords?.managerUnlock.touch() }
    showLocked()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var all: [SavedCard] { system.controller.allCards() }

  private func unlock() {
    guard locked, !authenticating, let passwords = system.passwords else { return }
    authenticating = true
    lockView.authenticating = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      let ok = await passwords.unlockManager(reason: "access your saved cards")
      // The list first: the lock hidden before it stops waiting on the sheet, so no Touch ID wait starts in it.
      if ok { self.didUnlock() }
      self.authenticating = false
      self.lockView.authenticating = false
    }
  }

  /// Touch ID in the lock recognized a finger: the shared unlock opens, as after the sheet.
  private func unlockedByTouchID() {
    guard locked, !authenticating, let passwords = system.passwords else { return }
    Task { @MainActor [weak self] in
      await passwords.managerUnlockedByTouchID()
      guard let self, passwords.managerUnlocked else { return }
      self.didUnlock()
    }
  }

  private func didUnlock() {
    system.controller.storeDidChange()
    locked = false
    showLocked()
  }

  private func showLocked() {
    lockView.isHidden = !locked
    for v in [caption as NSView, newButton, newGlass, card, cardGlass] { v.isHidden = locked }
    needsLayout = true
  }

  private func rebuildList() {
    for r in rows { r.removeFromSuperview() }
    let cards = all
    listed = cards
    empty.isHidden = !cards.isEmpty
    rows = cards.enumerated().map { index, saved in
      let row = AddressRow(symbol: "creditcard.fill", title: saved.displayName, summary: saved.summary,
                               isSelected: selection == saved.id && !creating, accent: colors.accent) { [weak self] in self?.pick(saved) }
      ViewAnchors.tag(row, "autofill.card.row.\(index)")
      row.listKey = saved.id
      // A row made again keeps the hover it had.
      row.setHover(hover.current == saved.id)
      row.pointerCrossed = { [weak self] in self?.hover.sync() }
      return row
    }
    for r in rows { listColumn.addSubview(r) }
    hover.syncSoon()
    needsLayout = true
  }

  private func pick(_ saved: SavedCard) {
    creating = false
    if selection == saved.id {
      selection = nil
      close()
    } else {
      selection = saved.id
      open(original: saved)
    }
    rebuildList()
  }

  private func startNew() {
    creating = true
    selection = nil
    open(original: nil)
    rebuildList()
  }

  private func open(original: SavedCard?) {
    let wasOpen = detail != nil
    detail?.removeFromSuperview()
    let view = CardDetail(app: app, system: system, original: original, colors: colors) { [weak self] saved in
      guard let self else { return }
      self.creating = false
      self.selection = saved?.id
      if let saved { self.open(original: saved) } else { self.close() }
      self.rebuildList()
    }
    ViewAnchors.tag(view, "autofill.card.detail")
    card.addSubview(view)
    detail = view
    layoutCard()
    if !wasOpen, let layer = view.layer {
      let animation = AnimationPolicy.app(.slowSmooth)
      let end = view.frame
      view.frame = end.offsetBy(dx: card.bounds.width - end.minX, dy: 0)
      layer.opacity = 0
      LayerMotion.set(view, frame: end, animation: animation)
      LayerMotion.set(layer, "opacity", to: 1, animation: animation)
    }
  }

  private func close() {
    guard let view = detail, let layer = view.layer else { return }
    detail = nil
    let animation = AnimationPolicy.app(.slowSmooth)
    let gone = view.frame.offsetBy(dx: card.bounds.width - view.frame.minX, dy: 0)
    CATransaction.begin()
    CATransaction.setCompletionBlock { view.removeFromSuperview() }
    LayerMotion.set(view, frame: gone, animation: animation)
    LayerMotion.set(layer, "opacity", to: 0, animation: animation)
    CATransaction.commit()
    layoutCard(animation: animation)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    lockView.frame = bounds
    newButton.frame = CGRect(x: bounds.width - 32, y: 0, width: 32, height: 32)
    newGlass.frame = newButton.frame
    newButton.radius = 5
    if let g = SymbolImages.image("plus", pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: newGlyph)
      newGlyph.frame = CGRect(x: (32 - g.size.width) / 2, y: (32 - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    caption.textColor = .secondaryLabelColor
    let cw = newButton.frame.minX - 6 - 4
    let ch = ceil(caption.sizeThatFits(NSSize(width: cw + 4, height: .greatestFiniteMagnitude)).height)
    caption.frame = CGRect(x: 4 - 2, y: (32 - ch) / 2, width: cw + 4, height: ch)
    // 10 pt under the toolbar, as on the passwords' list.
    card.frame = CGRect(x: 0, y: 32 + 10, width: bounds.width, height: max(0, bounds.height - 32 - 10))
    cardGlass.frame = card.frame
    layoutCard()
  }

  private func layoutCard(animation: Animation? = nil) {
    let appearance = effectiveAppearance
    // Its rows (r6) 4 pt in from the card's r10, so their corners are concentric (design rule R3); their words, and the
    // header's, 14 pt in, as on the passwords' list and the tab strip above.
    let inner = card.bounds.insetBy(dx: 4, dy: 0)
    // At most 400 pt and 62 % of the card, so the list keeps room in Settings' 671 pt page.
    let detailSize = min(400, floor(inner.width * 0.62))
    let detailWidth: CGFloat = detail == nil ? 0 : detailSize + 10
    // The list starts under the pinned header: its rows scroll out of sight at the header's bottom edge, never under its
    // glass, which is see-through to them.
    let hs = header.intrinsicContentSize
    let listTop = 10 + hs.height + 20 + 3
    let listRect = CGRect(x: inner.minX, y: listTop, width: max(0, inner.width - detailWidth), height: max(0, card.bounds.height - listTop))
    LayerMotion.set(listScroll, frame: listRect, animation: animation)
    detail?.frame = CGRect(x: listRect.maxX + 10, y: 10, width: detailSize, height: max(0, card.bounds.height - 20))
    header.textColor = .labelColor
    let headerRect = CGRect(x: listRect.minX, y: 10, width: listRect.width, height: hs.height + 20)
    headerBack.frame = card.bounds
    LayerMotion.set(headerLine, frame: CGRect(x: headerRect.minX + 10, y: headerRect.maxY, width: max(0, headerRect.width - 20), height: 1),
                    animation: animation)
    headerLine.backgroundColor = SettingsHairline.color(in: appearance)
    header.frame = CGRect(x: headerRect.minX + 10 - 2, y: headerRect.minY + 10, width: hs.width, height: hs.height)
    var y: CGFloat = 0
    let w = listRect.width
    if !empty.isHidden {
      empty.textColor = .secondaryLabelColor
      let es = empty.sizeThatFits(NSSize(width: w - 20 + 4, height: .greatestFiniteMagnitude))
      empty.frame = CGRect(x: 10 - 2, y: y + 10, width: w - 20 + 4, height: es.height)
      y += es.height + 20 + 3
    }
    for r in rows {
      let h = r.height
      r.frame = CGRect(x: 0, y: y, width: w, height: h)
      y += h + 3
    }
    listColumn.frame = CGRect(x: 0, y: 0, width: w, height: max(listRect.height, y))
  }
}

/// A card's card (`CardDetailView`, the tab unlocked so its number is read): the card (20 pt, the accent) and its name
/// (headline), Number, Name on card, Expiry beside Nickname (6 pt apart; empty ones hidden until Edit), copy buttons,
/// the status, and Delete / Cancel / Edit | Save; 20 pt in, on the background with an outline and shadow.
@MainActor
final class CardDetail: NSView, NSTextFieldDelegate {
  private struct Field {
    let title: String
    let icon: String?
    let placeholder: String
    var masked = false
  }

  private let app: AppState
  private let system: AutofillSystem
  private let original: SavedCard?
  private let onSaved: (SavedCard?) -> Void
  private var editing: Bool
  private var values: [String: String]
  private var status: String?
  private var deleteIntention = false
  private let icon = StillLayer()
  private let heading = Label(labelWithString: "")
  private var views: [[(field: Field, chrome: SettingsFieldFill, iconLayer: CALayer, text: NSTextField, copy: BasicButton)]] = []
  /// The hairline between the list and this part of the card (design rule G12: no raised card inside a card).
  private let divider = StillLayer()
  /// `.dewToolTip(title, side: .leading)` on a field's icon (or on its text when it has none), "Copy …" on its copy button.
  private var iconHosts: [NSView] = []
  private var fieldTips: [ToolTip] = []
  private let statusLabel = Label(labelWithString: "")
  private let warning = Label(labelWithString: "This can't be undone.")
  private var buttons: [StandardButton] = []
  /// The theme's colors, set by the manager (`layout()` reads no palette); Edit | Save takes the accent.
  var colors: PaletteColors {
    didSet {
      guard colors != oldValue else { return }
      if let save = buttons.last { save.color = colors.accent.opacity(0.3); save.hoveredColor = colors.accent.opacity(0.2) }
      needsLayout = true
    }
  }

  private static let layout: [[Field]] = [
    [Field(title: "Number", icon: "creditcard", placeholder: "card number", masked: true)],
    [Field(title: "Name on card", icon: "person.fill", placeholder: "name on card")],
    [Field(title: "Expiry", icon: "calendar", placeholder: "MM/YY"), Field(title: "Nickname", icon: nil, placeholder: "nickname (optional)")],
  ]

  init(app: AppState, system: AutofillSystem, original: SavedCard?, colors: PaletteColors, onSaved: @escaping (SavedCard?) -> Void) {
    self.app = app
    self.system = system
    self.original = original
    self.onSaved = onSaved
    self.colors = colors
    editing = original == nil
    let secret = original.flatMap { try? system.controller.store.cardSecret(id: $0.id) }
    values = ["Number": secret?.number ?? "", "Name on card": secret?.nameOnCard ?? "", "Expiry": original?.expiry ?? "",
              "Nickname": original?.nickname ?? ""]
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(divider)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(heading, 13, weight: .semibold)
    heading.lineBreakMode = .byTruncatingTail
    addSubview(heading)
    DewType.track(statusLabel, 13)
    addSubview(statusLabel)
    DewType.track(warning, 11)
    addSubview(warning)
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func value(_ title: String) -> String { values[title] ?? "" }

  private var preview: SavedCard { SavedCard(id: original?.id ?? UUID(), number: value("Number"), nickname: value("Nickname")) }

  private func rebuild() {
    for line in views { for v in line { v.chrome.removeFromSuperview(); v.iconLayer.removeFromSuperlayer(); v.text.removeFromSuperview(); v.copy.removeFromSuperview() } }
    views = []
    iconHosts.forEach { $0.removeFromSuperview() }
    iconHosts = []
    fieldTips = []
    for fields in Self.layout {
      var line: [(field: Field, chrome: SettingsFieldFill, iconLayer: CALayer, text: NSTextField, copy: BasicButton)] = []
      for field in fields where editing || !value(field.title).isEmpty {
        let chrome = SettingsFieldFill()
        addSubview(chrome)
        let iconLayer = StillLayer()
        layer?.addSublayer(iconLayer)
        let v = value(field.title)
        let text: NSTextField
        if editing {
          text = NSTextField(string: v)
          text.isBordered = false
          text.drawsBackground = false
          text.focusRingType = .none
          text.placeholderString = field.placeholder
          text.delegate = self
          text.identifier = NSUserInterfaceItemIdentifier(field.title)
        } else {
          text = Label(labelWithString: field.masked ? "•••• •••• •••• \(String(v.suffix(4)))" : v)
          text.isSelectable = !field.masked
          text.lineBreakMode = .byTruncatingTail
        }
        DewType.track(text, 13)
        text.setAccessibilityHelp(field.title)
        addSubview(text)
        let copy = BasicButton(symbol: "doc.on.doc")
        let title = field.title
        copy.action = { [weak self] in self?.copyValue(title) }
        copy.setAccessibilityLabel("Copy \(title.lowercased())")
        copy.isHidden = editing || v.isEmpty
        addSubview(copy)
        fieldTips.append(ToolTip(on: copy, app: app, text: { "Copy \(title.lowercased())" }))
        if field.icon != nil {
          let host = NSView()
          host.identifier = NSUserInterfaceItemIdentifier("icon.\(title)")
          addSubview(host)
          iconHosts.append(host)
          fieldTips.append(ToolTip(on: host, app: app, text: { title }, side: .leading))
        } else {
          fieldTips.append(ToolTip(on: text, app: app, side: .leading) { [DewToolTip(title)] })
        }
        line.append((field, chrome, iconLayer, text, copy))
      }
      if !line.isEmpty { views.append(line) }
    }
    for b in buttons { b.removeFromSuperview() }
    buttons = []
    if editing {
      if original != nil { buttons.append(button(deleteIntention ? "Delete permanently" : "Delete", color: .mildDanger) { [weak self] in self?.delete() }) }
      buttons.append(button("Cancel", color: .secondaryLabelColor) { [weak self] in
        guard let self else { return }
        self.deleteIntention = false
        self.onSaved(self.original)
      })
    }
    buttons.append(button(editing ? "Save" : "Edit", color: colors.accent) { [weak self] in self?.save() })
    needsLayout = true
  }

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

  func controlTextDidChange(_ obj: Notification) {
    guard let field = obj.object as? NSTextField, let name = field.identifier?.rawValue else { return }
    values[name] = field.stringValue
    needsLayout = true
  }

  private func copyValue(_ title: String) {
    guard let context = system.passwords?.context else { return }
    // Concealed and for this Mac only (SecretClipboard).
    context.copySecretToPasteboard(value(title))
    context.showToast(ToastRequest(title: "\(title) copied!", icon: "clipboard.fill", importance: .critical))
  }

  /// A change of mode or of the status line crossfades on the fast snap: what comes in fades in, what goes fades out.
  private func changeMode(_ change: () -> Void) {
    SettingsCrossfade.contents(self, colors: colors, animation: AnimationPolicy.app(.fastSnap), change)
  }

  private func save() {
    guard editing else {
      return changeMode {
        editing = true
        rebuild()
      }
    }
    let secret = CardSecret(number: value("Number"), nameOnCard: value("Name on card"))
    guard CardNumber.isValid(secret.number) else { return flash("Check the card number") }
    let expiry = value("Expiry")
    let parsed = expiry.trimmingCharacters(in: .whitespaces).isEmpty ? (month: 0, year: 0) : CardExpiry.parse(expiry)
    guard let parsed else { return flash("Expiry as MM/YY") }
    let saved = SavedCard(id: original?.id ?? UUID(), number: secret.number, nickname: value("Nickname"), expMonth: parsed.month, expYear: parsed.year)
    if let error = system.save(saved, secret: secret) { return flash(error) }
    editing = false
    onSaved(saved)
  }

  private func flash(_ text: String) {
    changeMode {
      status = text
      needsLayout = true
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(1.5))
      guard let self, self.status == text else { return }
      self.changeMode {
        self.status = nil
        self.needsLayout = true
      }
    }
  }

  private func delete() {
    guard let original else { return }
    if deleteIntention {
      system.delete(original)
      onSaved(nil)
    } else {
      changeMode {
        deleteIntention = true
        rebuild()
      }
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    divider.frame = CGRect(x: -5.5, y: 0, width: 1, height: bounds.height)
    divider.backgroundColor = SettingsHairline.color(in: appearance)
    let inner = bounds.insetBy(dx: 20, dy: 20)
    if let g = SymbolImages.image("creditcard.fill", pointSize: 20, color: colors.accent, appearance: appearance, scale: scale) {
      g.apply(to: icon)
      icon.frame = CGRect(x: inner.minX + (30 - g.size.width) / 2, y: inner.minY + (32 - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    heading.stringValue = value("Number").isEmpty ? "New card" : preview.displayName
    heading.textColor = .labelColor
    let hs = heading.intrinsicContentSize
    heading.frame = CGRect(x: inner.minX + 40 - 2, y: inner.minY + (32 - hs.height) / 2, width: min(hs.width, inner.width - 40 + 4), height: hs.height)
    var y = inner.minY + 32 + 4 + 10
    for line in views {
      let count = CGFloat(line.count)
      let fieldWidth = (inner.width - (count - 1) * 6) / count
      var x = inner.minX
      var lineHeight: CGFloat = 0
      for v in line {
        var fx = x
        if let symbol = v.field.icon, let g = SymbolImages.image(symbol, pointSize: 13, color: NSColor.secondaryLabelColor.opacity(0.7), appearance: appearance, scale: scale) {
          g.apply(to: v.iconLayer)
          v.iconLayer.frame = CGRect(x: x + (20 - g.size.width) / 2, y: y + 8, width: g.size.width, height: g.size.height)
          iconHosts.first { $0.identifier?.rawValue == "icon.\(v.field.title)" }?.frame = CGRect(x: x, y: y, width: 20, height: v.iconLayer.frame.maxY - y + 8)
          fx += 28
        }
        let cw = max(0, x + fieldWidth - fx)
        let th = max(16, ceil(v.text.intrinsicContentSize.height))
        let h = th + 12
        v.chrome.frame = CGRect(x: fx, y: y, width: cw, height: h)
        var textEnd = fx + cw - 8
        if !v.copy.isHidden {
          let cs = v.copy.fittingSize
          v.copy.frame = CGRect(x: textEnd - cs.width, y: y + (h - cs.height) / 2, width: cs.width, height: cs.height)
          textEnd = v.copy.frame.minX - 4
        }
        v.text.textColor = .labelColor
        v.text.frame = CGRect(x: fx + 8 - 2, y: y + 6, width: max(0, textEnd - fx - 8 + 4), height: th)
        lineHeight = max(lineHeight, h)
        x += fieldWidth + 6
      }
      y += lineHeight + 6
    }
    statusLabel.isHidden = status == nil
    statusLabel.stringValue = status ?? ""
    statusLabel.textColor = .mildDanger
    let ss = statusLabel.intrinsicContentSize
    statusLabel.frame = CGRect(x: inner.minX - 2, y: y + 4, width: min(ss.width, inner.width + 4), height: ss.height)
    var bx = inner.maxX
    var bh: CGFloat = 0
    for b in buttons.reversed() {
      guard let l = b.content.subviews.first as? NSTextField else { continue }
      let ls = l.intrinsicContentSize
      let s = CGSize(width: ls.width - 4 + 20, height: ls.height + 16)
      bh = s.height
      b.frame = CGRect(x: bx - s.width, y: inner.maxY - s.height, width: s.width, height: s.height)
      l.textColor = .labelColor
      l.frame = CGRect(x: 8, y: 8, width: ls.width, height: ls.height)
      bx = b.frame.minX - 8
    }
    if editing, original != nil, let first = buttons.first { first.frame.origin.x = inner.minX }
    warning.textColor = NSColor.secondaryLabelColor.opacity(0.7)
    warning.alphaValue = deleteIntention ? 1 : 0
    let ws = warning.intrinsicContentSize
    warning.frame = CGRect(x: inner.minX - 2, y: inner.maxY - bh - 3 - ws.height, width: ws.width, height: ws.height)
  }
}
