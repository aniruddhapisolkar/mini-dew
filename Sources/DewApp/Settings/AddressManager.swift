import AppKit
import DewCore

/// The saved addresses (Autofill/Views/AddressManagerView.swift's `AddressManagerView`, in AppKit), built like the
/// passwords': a search field and New over the list ("Saved addresses", pinned) and, once one is picked or a new one
/// started, its card (460 pt) sliding in from the right: Label, Name, Company, Street, City, State / region, Postcode,
/// Country, Phone, Email, with Edit / Save / Cancel and Delete (→ "Delete permanently"). No lock.
///
/// Tooltips: New address; each field's name on its icon (or on its words without one).
@MainActor
final class AddressManager: NSView {
  private let app: AppState
  private let system: AutofillSystem
  private let search: PrefSearchField
  private let newButton = StandardButton()
  private var newTip: ToolTip?
  private let newGlyph = StillLayer()
  /// Flipped, as its frames are laid out top-down (a plain view put the header at the card's bottom, under the list).
  private let card = PasswordsFlipped()
  private let listScroll = NSScrollView()
  private let listColumn = SettingsPage.Flipped()
  private let header = Label(labelWithString: "Saved addresses")
  /// The card's raised glass (one up from Settings' panel), and the + square's emboss (behind the button, so its hover
  /// shows).
  private lazy var cardGlass = SettingsRaisedCard(app: app)
  /// The hairline under the pinned header (design rule G12: no raised part inside the card).
  private let headerLine = StillLayer()
  private let newGlass = SettingsEmbossFace()
  /// The view holding `headerLine`, stacked under the header.
  private let headerBack = PasswordsHeaderBack()
  private let empty = WrapLabel(wrappingLabelWithString: "")
  private var rows: [AddressRow] = []
  /// The row under the pointer, by its address (`ScrollHover`): AppKit's entry and exit for a row a scroll moves under or
  /// out from under a still pointer come late, out of order or not at all, so a scroll and a row's own entry or exit read
  /// it from where the pointer is.
  private lazy var hover: ScrollHover<UUID> = ScrollHover(listScroll, row: { [weak self] sample in
    sample.row(in: self?.rows ?? [])?.listKey
  }, changed: { [weak self] old, new in
    for row in self?.rows ?? [] where row.listKey == old || row.listKey == new { row.setHover(row.listKey == new) }
  })
  private var selection: UUID?
  private var creating = false
  private var detail: AddressDetail?
  private var observation: StateObservation?
  /// The theme's colors, read by `paletteObservation`, not in `layout()`; its rows and card get them from here.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?

  init(app: AppState, system: AutofillSystem) {
    self.app = app
    self.system = system
    colors = PaletteColors(app.palette)
    search = PrefSearchField(app: app, placeholder: "Search addresses")
    super.init(frame: .zero)
    wantsLayer = true
    newTip = ToolTip(on: newButton, app: app, text: { "New address" })
    search.changed = { [weak self] in self?.rebuildList() }
    addSubview(search)
    newButton.hoveredColor = NSColor.labelColor.opacity(0.06)
    newButton.content.wantsLayer = true
    newButton.content.layer?.addSublayer(newGlyph)
    newButton.action = { [weak self] in self?.startNew() }
    newButton.setAccessibilityLabel("New address")
    newButton.setAccessibilityIdentifier("autofill.addresses.new")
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
      self.rebuildList()
    })
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      for row in self.rows { row.accent = colors.accent }
      self.detail?.colors = colors
      self.needsLayout = true
    }
    rebuildList()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var all: [SavedAddress] { system.controller.allAddresses() }

  private var visible: [SavedAddress] {
    let terms = search.text.lowercased().split(separator: " ").map(String.init)
    guard !terms.isEmpty else { return all }
    return all.filter { address in
      let a = address.trimmed
      let keywords = [a.label, a.fullName, a.company, a.street, a.city, a.region, a.postcode, a.country, a.phone, a.email].joined(separator: " ").lowercased()
      return terms.allSatisfy(keywords.contains)
    }
  }

  private func rebuildList() {
    for r in rows { r.removeFromSuperview() }
    let shown = visible
    empty.isHidden = !shown.isEmpty
    empty.stringValue = all.isEmpty ? "No saved addresses yet. Dew offers to save one when you fill in an address form." : "No matches"
    rows = shown.enumerated().map { index, address in
      let row = AddressRow(address: address, isSelected: selection == address.id && !creating, accent: colors.accent) { [weak self] in
        self?.pick(address)
      }
      ViewAnchors.tag(row, "autofill.address.row.\(index)")
      row.listKey = address.id
      // A row made again keeps the hover it had.
      row.setHover(hover.current == address.id)
      row.pointerCrossed = { [weak self] in self?.hover.sync() }
      return row
    }
    for r in rows { listColumn.addSubview(r) }
    needsLayout = true
    // Rows made again under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  private func pick(_ address: SavedAddress) {
    creating = false
    if selection == address.id {
      selection = nil
      close()
    } else {
      selection = address.id
      open(original: address)
    }
    rebuildList()
  }

  private func startNew() {
    creating = true
    selection = nil
    open(original: nil)
    rebuildList()
  }

  private func open(original: SavedAddress?) {
    let wasOpen = detail != nil
    detail?.removeFromSuperview()
    let view = AddressDetail(app: app, system: system, original: original, colors: colors) { [weak self] saved in
      guard let self else { return }
      self.creating = false
      self.selection = saved?.id
      if let saved { self.open(original: saved) } else { self.close() }
      self.rebuildList()
    }
    ViewAnchors.tag(view, "autofill.address.detail")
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
    let fs = search.fittingSize
    let bar = max(32, fs.height)
    newButton.frame = CGRect(x: bounds.width - 32, y: (bar - 32) / 2, width: 32, height: 32)
    newGlass.frame = newButton.frame
    newButton.radius = 5
    if let g = SymbolImages.image("plus", pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: newGlyph)
      newGlyph.frame = CGRect(x: (32 - g.size.width) / 2, y: (32 - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    search.frame = CGRect(x: 0, y: (bar - fs.height) / 2, width: max(0, newButton.frame.minX - 6), height: fs.height)
    // 10 pt under the toolbar, as on the passwords' list.
    card.frame = CGRect(x: 0, y: bar + 10, width: bounds.width, height: max(0, bounds.height - bar - 10))
    cardGlass.frame = card.frame
    layoutCard()
  }

  private func layoutCard(animation: Animation? = nil) {
    let appearance = effectiveAppearance
    // Its rows (r6) 4 pt in from the card's r10, so their corners are concentric (design rule R3); their words, and the
    // header's, 14 pt in, as on the passwords' list and the tab strip above.
    let inner = card.bounds.insetBy(dx: 4, dy: 0)
    // At most 460 pt and 62 % of the card, so the list keeps room in Settings' 671 pt page.
    let detailSize = min(460, floor(inner.width * 0.62))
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

/// An address in the list (`AddressRow`): a house (a building for "Work"), gray, 20 pt; its title (body medium) over its
/// summary (caption, gray), 10 pt in; the accent at 40 % when picked, 24 % while hovered, r6.
@MainActor
final class AddressRow: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let isSelected: Bool
  /// The theme's accent, set by the list (`layout()` reads no palette).
  var accent: NSColor { didSet { if accent != oldValue { needsLayout = true } } }
  private let action: () -> Void
  private let icon = StillLayer()
  private let rowSymbol: String
  private let title = Label(labelWithString: "")
  private let summary = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// Its key in its list's hover (`AddressManager`'s: the address), nil out of one.
  var listKey: UUID?
  /// The pointer came onto or off this row: its list reads the hover again from where it is (`ScrollHover`). Without one
  /// its own entry and exit set its hover.
  var pointerCrossed: (() -> Void)?

  convenience init(address: SavedAddress, isSelected: Bool, accent: NSColor, action: @escaping () -> Void) {
    self.init(symbol: address.label.lowercased() == "work" ? "building.2.fill" : "house.fill", title: address.title,
              summary: address.summary, isSelected: isSelected, accent: accent, action: action)
  }

  /// Any saved thing's row (a card's too: `CardRow`).
  init(symbol: String, title text: String, summary detail: String, isSelected: Bool, accent: NSColor, action: @escaping () -> Void) {
    self.isSelected = isSelected
    self.accent = accent
    self.action = action
    rowSymbol = symbol
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.cornerCurve = .continuous
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(title, 13, weight: .medium)
    title.stringValue = text
    title.lineBreakMode = .byTruncatingTail
    addSubview(title)
    DewType.track(summary, 11)
    summary.stringValue = detail
    summary.isHidden = detail.isEmpty
    summary.lineBreakMode = .byTruncatingTail
    addSubview(summary)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(text)
    Pointer.button(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  var height: CGFloat { max(20, ceil(title.intrinsicContentSize.height) + (summary.isHidden ? 0 : ceil(summary.intrinsicContentSize.height))) + 20 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = accent.opacity((isSelected ? 1 : hovering ? 0.6 : 0) * 0.4).cgColor(in: appearance)
    if let g = SymbolImages.image(rowSymbol, pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: icon)
      icon.frame = CGRect(x: 10 + (20 - g.size.width) / 2, y: (bounds.height - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    title.textColor = .labelColor
    summary.textColor = .secondaryLabelColor
    let ts = title.intrinsicContentSize, ss = summary.isHidden ? .zero : summary.intrinsicContentSize
    let x: CGFloat = 40
    let w = max(0, bounds.width - x - 10 + 4)
    let top = (bounds.height - ts.height - ss.height) / 2
    title.frame = CGRect(x: x - 2, y: top, width: min(ts.width, w), height: ts.height)
    summary.frame = CGRect(x: x - 2, y: top + ts.height, width: min(ss.width, w), height: ss.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// The hover look on or off: set by its list's hover, or by its own entry and exit out of one.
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

/// An address's card (`AddressDetailView`): the house (20 pt, the accent) and its title (headline), then its fields 6 pt
/// apart (read-only until Edit; empty ones hidden then, "—" otherwise; City beside State / region and Postcode beside
/// Country), the status line, and Delete / Cancel / Edit | Save; 20 pt in, on the background with an outline and shadow.
@MainActor
final class AddressDetail: NSView, NSTextFieldDelegate {
  private struct Spec {
    let title: String
    let icon: String?
    let placeholder: String
    let key: WritableKeyPath<SavedAddress, String>
    var lines = false
  }

  private let app: AppState
  private let system: AutofillSystem
  private let original: SavedAddress?
  private let onSaved: (SavedAddress?) -> Void
  private var editing: Bool
  private var draft: SavedAddress
  private var status: String?
  private var deleteIntention = false
  private let icon = StillLayer()
  private let heading = Label(labelWithString: "")
  private let scroll = NSScrollView()
  private let column = SettingsPage.Flipped()
  /// Each line: one field or two side by side.
  private var lines: [[(spec: Spec, chrome: SettingsFieldFill, iconLayer: CALayer, text: NSTextField)]] = []
  /// The hairline between the list and this part of the card (design rule G12: no raised card inside a card).
  private let divider = StillLayer()
  /// `.dewToolTip(title, side: .leading)` on a field's icon, or on its words when it has none.
  private var iconHosts: [String: NSView] = [:]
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

  init(app: AppState, system: AutofillSystem, original: SavedAddress?, colors: PaletteColors, onSaved: @escaping (SavedAddress?) -> Void) {
    self.app = app
    self.system = system
    self.original = original
    self.onSaved = onSaved
    self.colors = colors
    editing = original == nil
    draft = original ?? SavedAddress()
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(divider)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(heading, 13, weight: .semibold)
    heading.lineBreakMode = .byTruncatingTail
    addSubview(heading)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.documentView = column
    column.wantsLayer = true
    addSubview(scroll)
    DewType.track(statusLabel, 13)
    addSubview(statusLabel)
    DewType.track(warning, 11)
    addSubview(warning)
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var specLines: [[Spec]] {
    [[Spec(title: "Label", icon: "tag.fill", placeholder: "label (optional): Home, Work", key: \.label)],
     [Spec(title: "Name", icon: "person.fill", placeholder: "full name", key: \.fullName)],
     [Spec(title: "Company", icon: "building.2.fill", placeholder: "company", key: \.company)],
     [Spec(title: "Street", icon: "signpost.right.fill", placeholder: "street address", key: \.street, lines: true)],
     [Spec(title: "City", icon: "building.columns.fill", placeholder: "city", key: \.city),
      Spec(title: "State / region", icon: draft.city.isEmpty && !editing ? "building.columns.fill" : nil, placeholder: "state / region", key: \.region)],
     [Spec(title: "Postcode", icon: "number", placeholder: "postcode", key: \.postcode),
      Spec(title: "Country", icon: draft.postcode.isEmpty && !editing ? "globe" : nil, placeholder: "country", key: \.country)],
     [Spec(title: "Phone", icon: "phone.fill", placeholder: "phone", key: \.phone)],
     [Spec(title: "Email", icon: "envelope.fill", placeholder: "email", key: \.email)]]
  }

  private func rebuild() {
    for line in lines { for f in line { f.chrome.removeFromSuperview(); f.iconLayer.removeFromSuperlayer(); f.text.removeFromSuperview() } }
    lines = []
    iconHosts.values.forEach { $0.removeFromSuperview() }
    iconHosts = [:]
    fieldTips = []
    for specs in specLines {
      var line: [(spec: Spec, chrome: SettingsFieldFill, iconLayer: CALayer, text: NSTextField)] = []
      for spec in specs where editing || !draft[keyPath: spec.key].isEmpty {
        let chrome = SettingsFieldFill()
        column.addSubview(chrome)
        let iconLayer = StillLayer()
        column.layer?.addSublayer(iconLayer)
        let value = draft[keyPath: spec.key]
        let text: NSTextField
        if editing {
          text = spec.lines ? WrapLabel(wrappingLabelWithString: value) : NSTextField(string: value)
          text.isEditable = true
          text.isSelectable = true
          text.isBordered = false
          text.drawsBackground = false
          text.focusRingType = .none
          text.placeholderString = spec.placeholder
          text.delegate = self
          text.identifier = NSUserInterfaceItemIdentifier(spec.title)
          if spec.lines { text.maximumNumberOfLines = 3 }
        } else {
          text = Label(labelWithString: value.isEmpty ? "—" : value)
          text.isSelectable = true
          text.maximumNumberOfLines = spec.lines ? 3 : 1
          text.lineBreakMode = .byTruncatingTail
          text.textColor = value.isEmpty ? NSColor.secondaryLabelColor.opacity(0.6) : .labelColor
        }
        DewType.track(text, 13)
        text.setAccessibilityHelp(spec.title)
        column.addSubview(text)
        let title = spec.title
        if spec.icon != nil {
          let host = NSView()
          column.addSubview(host)
          iconHosts[title] = host
          fieldTips.append(ToolTip(on: host, app: app, text: { title }, side: .leading))
        } else {
          fieldTips.append(ToolTip(on: text, app: app, side: .leading) { [DewToolTip(title)] })
        }
        line.append((spec, chrome, iconLayer, text))
      }
      if !line.isEmpty { lines.append(line) }
    }
    for b in buttons { b.removeFromSuperview() }
    buttons = []
    if editing {
      if original != nil { buttons.append(button(deleteIntention ? "Delete permanently" : "Delete", color: .mildDanger) { [weak self] in self?.delete() }) }
      buttons.append(button("Cancel", color: .secondaryLabelColor) { [weak self] in self?.cancel() })
    }
    let save = button(editing ? "Save" : "Edit", color: colors.accent) { [weak self] in self?.save() }
    save.setAccessibilityIdentifier("autofill.address.save")
    buttons.append(save)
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
    guard let field = obj.object as? NSTextField, let name = field.identifier?.rawValue,
          let spec = specLines.joined().first(where: { $0.title == name }) else { return }
    draft[keyPath: spec.key] = field.stringValue
    needsLayout = true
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
    let entry = draft.trimmed
    if let error = system.save(entry) { return flash(error) }
    editing = false
    onSaved(entry)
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

  private func cancel() {
    deleteIntention = false
    guard let original else { return onSaved(nil) }
    changeMode {
      editing = false
      draft = original
      rebuild()
    }
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    divider.frame = CGRect(x: -5.5, y: 0, width: 1, height: bounds.height)
    divider.backgroundColor = SettingsHairline.color(in: appearance)
    let inner = bounds.insetBy(dx: 20, dy: 20)
    if let g = SymbolImages.image("house.fill", pointSize: 20, color: colors.accent, appearance: appearance, scale: scale) {
      g.apply(to: icon)
      icon.frame = CGRect(x: inner.minX + (30 - g.size.width) / 2, y: inner.minY + (32 - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
    heading.stringValue = draft.isEmpty && draft.label.isEmpty ? "New address" : draft.title
    heading.textColor = .labelColor
    let hs = heading.intrinsicContentSize
    heading.frame = CGRect(x: inner.minX + 40 - 2, y: inner.minY + (32 - hs.height) / 2, width: min(hs.width, inner.width - 40 + 4), height: hs.height)
    // The footer at the bottom: the buttons, the warning over them.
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
    // Hidden, not only clear, outside delete mode: the fields scroll under it then, and a clear label still takes clicks.
    warning.isHidden = !deleteIntention
    let ws = warning.intrinsicContentSize
    let footerTop = inner.maxY - bh - 3 - ws.height
    warning.frame = CGRect(x: inner.minX - 2, y: footerTop, width: ws.width, height: ws.height)
    // The fields end over the buttons, or over the warning while it shows (after Delete), so the room it keeps while
    // hidden goes to the fields.
    let fieldsEnd = deleteIntention ? footerTop : inner.maxY - bh
    statusLabel.isHidden = status == nil
    statusLabel.stringValue = status ?? ""
    statusLabel.textColor = .mildDanger
    let ss = statusLabel.intrinsicContentSize
    let statusHeight = status == nil ? 0 : ss.height + 10
    statusLabel.frame = CGRect(x: inner.minX - 2, y: fieldsEnd - 10 - ss.height, width: min(ss.width, inner.width + 4), height: ss.height)
    // The fields scroll between the header (32 pt and 4) and the status.
    let top = inner.minY + 32 + 4 + 10
    scroll.frame = CGRect(x: inner.minX, y: top, width: inner.width, height: max(0, fieldsEnd - 10 - statusHeight - top))
    var y: CGFloat = 0
    let w = inner.width
    for line in lines {
      let count = CGFloat(line.count)
      let fieldWidth = (w - (count - 1) * 6) / count
      var x: CGFloat = 0
      var lineHeight: CGFloat = 0
      for f in line {
        var fx = x
        if let symbol = f.spec.icon, let g = SymbolImages.image(symbol, pointSize: 13, color: NSColor.secondaryLabelColor.opacity(0.7), appearance: appearance, scale: scale) {
          g.apply(to: f.iconLayer)
          f.iconLayer.isHidden = false
          fx += 20 + 8
          f.iconLayer.frame = CGRect(x: x + (20 - g.size.width) / 2, y: y + 8, width: g.size.width, height: g.size.height)
          iconHosts[f.spec.title]?.frame = CGRect(x: x, y: y, width: 20, height: f.iconLayer.frame.maxY - y + 8)
        } else {
          f.iconLayer.isHidden = true
        }
        let cw = max(0, x + fieldWidth - fx)
        let th = max(16, ceil(f.text.sizeThatFits(NSSize(width: cw - 16 + 4, height: .greatestFiniteMagnitude)).height))
        let h = th + 12
        f.chrome.frame = CGRect(x: fx, y: y, width: cw, height: h)
        f.text.frame = CGRect(x: fx + 8 - 2, y: y + 6, width: cw - 16 + 4, height: th)
        lineHeight = max(lineHeight, h)
        x += fieldWidth + 6
      }
      y += lineHeight + 6
    }
    column.frame = CGRect(x: 0, y: 0, width: w, height: max(scroll.frame.height, y))
  }
}
