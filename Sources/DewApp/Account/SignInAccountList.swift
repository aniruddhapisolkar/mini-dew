import AppKit
import DewCore

/// The sign-in card's list of the accounts whose data is on this Mac (`AccountDataFolders.StoredAccount`), last used
/// first, with "Use another account" at its end: one surface (r10, the card buttons' fill and edge, 4 pt in on every
/// side), rows 48 pt (r6, concentric), a hairline under the words between rows. A row under the pointer is primary at 5 %,
/// pressed or keyed (the arrows) 8 %, the press 98.5 %. An account row shows its ⋯ (Remove from this Mac) under the
/// pointer, and a spinner while its sign-in waits. This Mac's own data, used without an account, is a row after the
/// accounts when the card is over an account's data (`SignInCard`). More than `visibleAccounts` rows scroll inside, "Use
/// another account" staying under them.
@MainActor
final class SignInAccountList: NSView, ListRow {
  static let rowHeight: CGFloat = 48
  static let inset: CGFloat = 4
  static let visibleAccounts = 3

  private let rows: [SignInAccountRow]
  private let another: SignInAccountRow
  private let scroll = NSScrollView()
  private let document = Document()
  private let edge = StillShapeLayer()
  private var lines: [StillLayer] = []
  /// The row the arrows picked (an index into `allRows`); nil until an arrow is pressed.
  private(set) var keyed: Int?
  /// The account row under the pointer, by its place in `rows` (`ScrollHover`): AppKit's entry and exit for a row a scroll
  /// moves under or out from under a still pointer come late, out of order or not at all, so a scroll and a row's own
  /// entry or exit read it from where the pointer is; only while Dew is active, as the rows' own tracking was. "Use
  /// another account" sits under the scroll and keeps its own. The arrows' row (`keyed`) is apart from it, as before.
  private lazy var hover: ScrollHover<Int> = ScrollHover(scroll, scrolled: { sync in
    if NSApp.isActive { sync() }
  }, row: { [weak self] sample in
    guard let self, let under = sample.row(in: self.rows) else { return nil }
    return self.rows.firstIndex { $0 === under }
  }, changed: { [weak self] old, new in
    guard let self else { return }
    for k in [old, new].compactMap({ $0 }) where self.rows.indices.contains(k) { self.rows[k].setHovering(k == new) }
  })

  var allRows: [SignInAccountRow] { rows + [another] }

  /// `busy`: the folder whose sign-in is under way (its row spins, every row waits). `removable`: whether a row offers
  /// Remove from this Mac (never the data open now). `thisMac`: This Mac's row (opened and removed by its own actions).
  init(accounts: [AccountDataFolders.StoredAccount], thisMac: AccountDataFolders.ThisMacData? = nil, busy: String?, enabled: Bool,
       removable: (AccountDataFolders.StoredAccount) -> Bool,
       choose: @escaping (AccountDataFolders.StoredAccount) -> Void,
       remove: @escaping (AccountDataFolders.StoredAccount) -> Void,
       openThisMac: @escaping () -> Void = {}, removeThisMac: @escaping () -> Void = {},
       another: @escaping () -> Void) {
    rows = accounts.map { stored in
      SignInAccountRow(kind: .account(stored), removable: removable(stored), action: { choose(stored) }, remove: { remove(stored) })
    } + (thisMac.map { [SignInAccountRow(kind: .thisMac($0), removable: true, action: openThisMac, remove: removeThisMac)] } ?? [])
    self.another = SignInAccountRow(kind: .another, removable: false, action: another, remove: nil)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 10
    layer?.cornerCurve = .continuous
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = rows.count > Self.visibleAccounts
    scroll.autohidesScrollers = true
    scroll.verticalScrollElasticity = .none
    scroll.contentView.drawsBackground = false
    scroll.documentView = document
    addSubview(scroll)
    _ = hover
    for row in rows {
      row.isEnabled = enabled
      row.isBusy = row.folderName != nil && row.folderName == busy
      row.hoverChanged = { [weak self] in self?.placeLines() }
      row.pointerCrossed = { [weak self] in self?.hover.sync() }
      document.addSubview(row)
    }
    self.another.isEnabled = enabled
    self.another.hoverChanged = { [weak self] in self?.placeLines() }
    addSubview(self.another)
    ViewAnchors.tag(self, "signin.accounts")
    setAccessibilityElement(true)
    setAccessibilityRole(.list)
    setAccessibilityLabel("Accounts on this Mac")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var shownAccounts: Int { min(rows.count, Self.visibleAccounts) }

  func height(width: CGFloat) -> CGFloat { Self.inset * 2 + CGFloat(shownAccounts + 1) * Self.rowHeight }

  /// The arrows: the next row up or down (from none, the first or the last), stopping at the ends.
  func moveKeyed(by step: Int) {
    let count = allRows.count
    let next = keyed.map { max(0, min(count - 1, $0 + step)) } ?? (step > 0 ? 0 : count - 1)
    keyed = next
    for (k, row) in allRows.enumerated() { row.isKeyed = k == next }
    if next < rows.count { document.scrollToVisible(rows[next].frame) }
    placeLines()
  }

  /// Return: the keyed row's action. False when no row is keyed.
  func pressKeyed() -> Bool {
    guard let keyed, allRows.indices.contains(keyed), allRows[keyed].isEnabled else { return false }
    allRows[keyed].perform()
    return true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // The card buttons' fill and edge (`SignInButton`'s Google and secondary kinds).
    layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.1 : 0.75).cgColor(in: appearance)
    edge.frame = bounds
    edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 9.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
    CATransaction.commit()
    let inner = bounds.insetBy(dx: Self.inset, dy: Self.inset)
    let h = Self.rowHeight
    scroll.frame = CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: CGFloat(shownAccounts) * h)
    document.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: CGFloat(rows.count) * h)
    for (k, row) in rows.enumerated() { row.frame = CGRect(x: 0, y: CGFloat(k) * h, width: document.bounds.width, height: h) }
    another.frame = CGRect(x: inner.minX, y: scroll.frame.maxY, width: inner.width, height: h)
    placeLines()
  }

  /// A hairline (1 pt, primary 7 %) under the words between two rows, but not beside a row that's lit (hovered,
  /// pressed or keyed): its fill is the divide there.
  private func placeLines() {
    let appearance = effectiveAppearance
    let all = allRows
    let color = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    var used = 0
    for k in 1..<all.count {
      guard !all[k].isLit, !all[k - 1].isLit else { continue }
      let row = all[k]
      // In the list's own space (the account rows scroll; a line under the scroll's edge isn't drawn).
      let top = convert(CGPoint(x: 0, y: row.bounds.minY), from: row).y
      guard top > Self.inset, top < bounds.height - Self.inset else { continue }
      if used == lines.count {
        let line = StillLayer()
        layer?.addSublayer(line)
        lines.append(line)
      }
      let line = lines[used]
      line.isHidden = false
      line.backgroundColor = color
      let x = Self.inset + SignInAccountRow.textX
      line.frame = CGRect(x: x, y: top - 0.5, width: max(0, bounds.width - x - Self.inset - 10), height: 1)
      used += 1
    }
    for line in lines[used...] { line.isHidden = true }
    CATransaction.commit()
  }

  private final class Document: NSView {
    override var isFlipped: Bool { true }
  }
}

/// A row of the sign-in card's account list: an account (its letter avatar in its color, `AccountProfileRow`'s; the name
/// over the address, or the address alone), This Mac (a laptop, "Without an account") or "Use another account".
@MainActor
final class SignInAccountRow: NSView {
  enum Kind {
    case account(AccountDataFolders.StoredAccount)
    case thisMac(AccountDataFolders.ThisMacData)
    case another
  }

  /// The data folder the row opens (nil: "Use another account").
  var folderName: String? {
    switch kind {
    case .account(let stored): stored.folderName
    case .thisMac(let data): data.folderName
    case .another: nil
    }
  }

  /// Where the words start: 10 in, the 28 pt avatar, 10 after it.
  static let textX: CGFloat = 48
  private static let avatarSize: CGFloat = 28

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func isAccessibilityEnabled() -> Bool { isEnabled }

  let kind: Kind
  private let avatar = StillLayer()
  private let fill = StillLayer()
  private let title = Label(labelWithString: "")
  private let subtitle = Label(labelWithString: "")
  private let more: TabActionIconButton?
  private let action: () -> Void
  private let remove: (() -> Void)?
  private var spinner: NSProgressIndicator?
  private var tracking: NSTrackingArea?
  private var hovering = false
  private var pressed = false
  var isEnabled = true { didSet { if isEnabled != oldValue { Pointer.refresh(self); needsLayout = true } } }
  var isBusy = false { didSet { if isBusy != oldValue { needsLayout = true } } }
  var isKeyed = false { didSet { if isKeyed != oldValue { needsLayout = true } } }
  var hoverChanged: (() -> Void)?
  /// The pointer came onto or off this row: its list reads the hover again from where it is (`ScrollHover`). Without
  /// one ("Use another account", out of the scroll) its own entry and exit set its hover.
  var pointerCrossed: (() -> Void)?
  /// Hovered, pressed or keyed: its fill shows.
  var isLit: Bool { isEnabled && (hovering || pressed || isKeyed) }

  init(kind: Kind, removable: Bool, action: @escaping () -> Void, remove: (() -> Void)?) {
    self.kind = kind
    self.action = action
    self.remove = removable ? remove : nil
    more = removable && remove != nil ? TabActionIconButton(symbol: "ellipsis") : nil
    super.init(frame: .zero)
    wantsLayer = true
    fill.cornerRadius = 6
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    avatar.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    avatar.contentsGravity = .center
    layer?.addSublayer(avatar)
    for label in [title, subtitle] {
      label.lineBreakMode = .byTruncatingMiddle
      label.maximumNumberOfLines = 1
      addSubview(label)
    }
    title.textColor = .labelColor
    DewType.track(subtitle, 12)
    subtitle.textColor = .secondaryLabelColor
    switch kind {
    case .account(let stored):
      if let name = stored.name {
        title.stringValue = name
        subtitle.stringValue = stored.email
      } else {
        title.stringValue = stored.email
        subtitle.isHidden = true
      }
      DewType.track(title, 14, weight: .medium)
      setAccessibilityLabel([stored.name, stored.email].compactMap { $0 }.joined(separator: ", "))
      ViewAnchors.tag(self, "signin.account.\(stored.email)")
      setAccessibilityIdentifier("signin.account.\(stored.email)")
    case .thisMac:
      title.stringValue = "This Mac"
      subtitle.stringValue = "Without an account"
      DewType.track(title, 14, weight: .medium)
      setAccessibilityLabel("This Mac, without an account")
      ViewAnchors.tag(self, "signin.thisMac")
      setAccessibilityIdentifier("signin.thisMac")
    case .another:
      title.stringValue = "Use another account"
      DewType.track(title, 14)
      subtitle.isHidden = true
      setAccessibilityLabel("Use another account")
      ViewAnchors.tag(self, "signin.anotherAccount")
      setAccessibilityIdentifier("signin.anotherAccount")
    }
    if let more {
      more.setAccessibilityLabel("More")
      more.action = { [weak self] in self?.showMenu() }
      more.isHidden = true
      addSubview(more)
      if case .account(let stored) = kind { ViewAnchors.tag(more, "signin.account.more.\(stored.email)") }
      if case .thisMac = kind { ViewAnchors.tag(more, "signin.thisMac.more") }
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
    if self.remove != nil {
      setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Remove from this Mac") { [weak self] in
        self?.remove?()
        return true
      }])
    }
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The row's own action (a click, or Return on a keyed row).
  func perform() {
    guard isEnabled else { return }
    action()
  }

  private func showMenu() {
    guard isEnabled, let more, let remove else { return }
    let menu = Menus.menu([.button("Remove from this Mac", role: .destructive) { remove() }])
    menu.popUp(positioning: nil, at: CGPoint(x: 0, y: more.bounds.maxY + 4), in: more)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the row's hover look
    let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the row's hover look
  override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHovering(true) } }
  // Pointer action: none — the row's hover look
  override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { setHovering(false) } }

  /// The hover look on or off (the ⋯ with it), and the list's hairlines placed again (`hoverChanged`).
  func setHovering(_ on: Bool) {
    guard hovering != on else { return }
    hovering = on
    needsLayout = true
    hoverChanged?()
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    pressed = true
    needsLayout = true
    hoverChanged?()
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return }
    pressed = false
    needsLayout = true
    hoverChanged?()
    if bounds.contains(convert(event.locationInWindow, from: nil)) { perform() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.frame = bounds
    fill.backgroundColor = isLit ? NSColor.labelColor.opacity(pressed || isKeyed ? 0.08 : 0.05).cgColor(in: appearance) : nil
    let slot = CGRect(x: 10, y: (bounds.height - Self.avatarSize) / 2, width: Self.avatarSize, height: Self.avatarSize)
    let glyph: SymbolImages.Rendered?
    switch kind {
    case .account(let stored):
      let symbol = DewAccount.Profile(email: stored.email, name: stored.name ?? "").initialSymbol
      glyph = SymbolImages.image(symbol, pointSize: Self.avatarSize, color: AccountProfileRow.tint(for: stored.email),
                                 appearance: appearance, scale: scale)
    case .thisMac:
      glyph = SymbolImages.image("laptopcomputer", pointSize: 20, color: .secondaryLabelColor, appearance: appearance, scale: scale)
    case .another:
      glyph = SymbolImages.image("person.crop.circle.badge.plus", pointSize: 22, color: .secondaryLabelColor, appearance: appearance, scale: scale)
    }
    if let glyph {
      glyph.apply(to: avatar)
      avatar.frame = CGRect(origin: glyph.origin(centeredIn: slot, scale: scale), size: glyph.size)
    }
    let s: CGFloat = pressed ? 0.985 : 1
    if let layer { layer.transform = SignInReveal.transform(scale: s, dx: 0, dy: 0, of: layer) }
    CATransaction.commit()
    alphaValue = isEnabled || isBusy ? 1 : 0.5
    // The trailing part: the spinner while its sign-in waits, else the ⋯ under the pointer.
    var trailing = bounds.width - 10
    if isBusy {
      let spinner = self.spinner ?? {
        let view = NSProgressIndicator()
        view.style = .spinning
        view.controlSize = .small
        view.isIndeterminate = true
        addSubview(view)
        self.spinner = view
        return view
      }()
      spinner.isHidden = false
      spinner.startAnimation(nil)
      spinner.frame = CGRect(x: bounds.width - 12 - 16, y: (bounds.height - 16) / 2, width: 16, height: 16)
      trailing = spinner.frame.minX - 8
    } else if let spinner {
      spinner.stopAnimation(nil)
      spinner.isHidden = true
    }
    if let more {
      more.isHidden = !(hovering && isEnabled && !isBusy)
      more.frame = CGRect(x: bounds.width - 8 - 25, y: (bounds.height - 25) / 2, width: 25, height: 25)
      if !more.isHidden { trailing = more.frame.minX - 6 }
    }
    let width = max(0, trailing - Self.textX)
    let ts = title.intrinsicContentSize
    if subtitle.isHidden {
      title.frame = CGRect(x: Self.textX - 2, y: (bounds.height - ts.height) / 2, width: min(ts.width, width + 4), height: ts.height)
    } else {
      let ss = subtitle.intrinsicContentSize
      let top = (bounds.height - ts.height - 1 - ss.height) / 2
      title.frame = CGRect(x: Self.textX - 2, y: top, width: min(ts.width, width + 4), height: ts.height)
      subtitle.frame = CGRect(x: Self.textX - 2, y: top + ts.height + 1, width: min(ss.width, width + 4), height: ss.height)
    }
  }
}

/// A question over the sign-in card (Remove from this Mac): the command modals' backdrop over the whole card, a click on
/// it canceling, and the dialog card (`PromptCard`) in the middle with the panel shadow. The card itself takes Return and
/// Esc. The command modal layer isn't there while signed out, so the card shows its own.
@MainActor
final class SignInQuestionLayer: NSView {
  private let backdrop = ModalLayer.Backdrop()
  private let cardShadow = CardShadow(style: .glassPanel)
  private let card: NSView

  init(app: AppState, card: NSView, cancel: @escaping () -> Void) {
    self.card = card
    super.init(frame: .zero)
    backdrop.app = app
    backdrop.tap = cancel
    addSubview(backdrop)
    addSubview(cardShadow)
    addSubview(card)
    backdrop.restart(blur: true)
    ViewAnchors.tag(self, "signin.question")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    backdrop.frame = bounds
    let size = card.fittingSize
    card.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                        width: size.width, height: size.height)
    cardShadow.frame = bounds
    cardShadow.show([CardShadow.Card(rect: card.frame.insetBy(dx: 1, dy: 1), cornerRadius: 17, coverRadius: 17)], animation: nil)
  }
}

/// A dialog card's words (`PromptCard.markdown`, leading) that measure as they draw: the standard line breaking (no
/// word left alone on a last line) is off, so a measured height never comes out a line short.
@MainActor
final class SignInQuestionText: NSView, WidthMeasured {
  private let label = WrapLabel(wrappingLabelWithString: "")

  init(_ text: String) {
    super.init(frame: .zero)
    let words = NSMutableAttributedString(attributedString: PromptCard.markdown(text))
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .natural
    paragraph.lineBreakStrategy = []
    words.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: words.length))
    label.attributedStringValue = words
    addSubview(label)
    setAccessibilityElement(false)
    ViewAnchors.tag(self, "signin.questionText")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The words at `width`, and the 18 pt the card keeps under its text.
  func height(width: CGFloat) -> CGFloat {
    let bounds = NSRect(x: 0, y: 0, width: width + 4, height: .greatestFiniteMagnitude)
    return ceil(label.cell?.cellSize(forBounds: bounds).height ?? 0) + 18
  }

  override var fittingSize: NSSize { NSSize(width: PromptCard.width - 40, height: height(width: PromptCard.width - 40)) }

  override func layout() {
    super.layout()
    // The cell's 2 pt either side, as the card's own text (x 18 in a column at 20).
    label.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: max(0, bounds.height - 18))
  }
}
