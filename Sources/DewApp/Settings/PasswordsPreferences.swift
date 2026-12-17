import AppKit
import DewCore

/// Settings › Passwords (`PasswordsPreferencesView` with `AutofillManagerTabs`, in AppKit): the password manager picker,
/// 20 pt over the tab strip (Passwords, Addresses, Cards), 10 pt over the chosen list (whose search field is 10 pt over
/// its card: one gap down the strip, the field and the card), which ends 10 pt above the panel's bottom, level with the
/// page list's card beside it, so the panel's corners never cut it. In a page too short for that (a short window), the
/// list keeps `minContentHeight` and the page scrolls, as a `SettingsPage` does.
///
/// Tooltips: the toolbar's buttons; each field's name on its icon and "Copy …" on its copy button; the generator.
@MainActor
final class PasswordsPage: NSView {
  private let app: AppState
  private let env: CommandEnvironment
  private let system: PasswordsSystem?
  private var group: SettingsGroupView?
  private var listedIDs: [String] = []
  /// The picker's group as last built, its shape as shown, and what builds it again when what it read changes (a pick,
  /// its install starting, failing or landing), as `SettingsPage` does: the row follows without the section being left.
  private var built: Settings.Group?
  private var shownShape: String?
  private var groupObservation: StateObservation?
  /// "Ask for your Mac password" was in the group (`PasswordsSystem.offersUnlockChoice`): a lid opened or closed while
  /// Settings was away rebuilds it.
  private var listedFillUnlock = false
  private var tabs: [AutofillTab] = []
  private var section: AutofillSection
  private var content: NSView?
  /// The page's own scroll view and column, as a `SettingsPage`'s: only a page too short for its list scrolls.
  private let scroll = NSScrollView()
  private let column = SettingsPage.Flipped()
  private let fade = StillGradientLayer()

  init(app: AppState, env: CommandEnvironment) {
    self.app = app
    self.env = env
    system = app.passwords
    section = app.passwords?.autofill == nil ? .passwords : env.autofillSection
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = false
    scroll.verticalScrollElasticity = .none
    scroll.documentView = column
    addSubview(scroll)
    // The last 24 pt fade to clear while the page scrolls (the mask is on only then: a page that fits keeps its views
    // as they were, the lock's Touch ID glyph, macOS's own view, included).
    fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    scroll.wantsLayer = true
    rebuildGroup()
    // Back from installing a manager's Mac app: the list gains or loses it and moves it under Dew Keychain.
    NotificationCenter.default.addObserver(self, selector: #selector(appBecameActive), name: NSApplication.didBecomeActiveNotification,
                                           object: nil)
    if system?.autofill != nil {
      for tab in AutofillSection.allCases {
        let view = AutofillTab(app: app, title: tab.title) { [weak self] in self?.choose(tab) }
        view.setAccessibilityIdentifier("autofill.section.\(tab.rawValue)")
        ViewAnchors.tag(view, "autofill.section.\(tab.rawValue)")
        tabs.append(view)
        column.addSubview(view)
      }
    }
    showSection()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Room under the list: the page list's card's (10 pt above the panel's bottom), so the two cards end on one line.
  static let bottomInset: CGFloat = 10

  /// Room under the list while the page scrolls, for the fade over its last 24 pt to clear.
  static let fadeRoom: CGFloat = 24

  /// Settings' page in the smallest window: the sheet as `SettingsModalRoom` fits it under the top bar, less its header.
  static var smallestPageHeight: CGFloat {
    SettingsModalRoom(windowHeight: Metrics.windowMinSize.height, topBar: Metrics.topBarHeight, height: PreferencesView.height).height
      - PreferencesView.pageTop
  }

  /// The least the chosen list is given: what Settings' smallest page shows whole, over the fade, once scrolled to its
  /// end (its scroll view reaches the shadow's room past the page's top). That holds its toolbar, its header and two saved
  /// logins (207 pt); a shorter page scrolls to it.
  static var minContentHeight: CGFloat { smallestPageHeight + EmbossMetrics.shadowReach - fadeRoom }

  /// Only when the managers listed changed (an app came or went): a rebuild drops the picker's keyboard focus.
  @objc private func appBecameActive() {
    guard let provider = env.extensions as? any ExtensionDefaultsProviding,
          provider.passwordManagerChoices.map(\.id) != listedIDs || (system?.offersUnlockChoice == true) != listedFillUnlock else { return }
    rebuildGroup()
  }

  /// Built again from the settings (the managers listed, a row's own action).
  private func rebuildGroup() {
    if groupObservation == nil {
      groupObservation = StateObservation(read: { [weak self] in
        guard let self else { return }
        built = managerGroup()
      }, changed: { [weak self] _ in self?.showGroup() })
    } else {
      built = managerGroup()
    }
    showGroup()
  }

  /// The password manager picker (`SettingsDefaultPicker`) and, with Dew's AutoFill, its cards and addresses switch.
  private func managerGroup() -> Settings.Group? {
    guard let provider = env.extensions as? any ExtensionDefaultsProviding else { return nil }
    listedIDs = provider.passwordManagerChoices.map(\.id)
    var rows = [Settings.defaultPicker(.passwordManager, provider: provider)]
    // Where Touch ID can't answer, how long one Mac password keeps Dew Keychain open.
    listedFillUnlock = system?.offersUnlockChoice == true
    if let system, listedFillUnlock {
      let limits = PasswordsUnlockLimit.allCases
      var ask = Settings.Row(title: "Ask for your Mac password", subtitle: "When Dew shows, fills or copies a password or card.",
                             control: .picker(id: "passwords.fillUnlock", titles: limits.map(\.title),
                                              selected: { [app] in limits.firstIndex(of: app.preferences.passwordsUnlock) ?? 0 },
                                              pick: { [app] k in
                                                guard limits.indices.contains(k) else { return }
                                                app.preferences.passwordsUnlock = limits[k]
                                                system.applyUnlockChoice()  // a new choice asks again
                                              }))
      ask.frameID = "preferences.passwords.fillUnlock"
      rows.append(ask)
    }
    // Cards and addresses are Dew's whichever password manager fills logins; this turns them off (an extension that
    // fills them too would otherwise show its own menu beside Dew's).
    if system?.autofill != nil {
      rows.append(Settings.Row(title: "Fill cards and addresses with Dew",
                               control: .toggle(id: "autofill.fillCardsAndAddresses", disabled: false, disabledValue: false,
                                                get: { [app] in app.preferences.fillCardsAndAddresses },
                                                set: { [app] in app.setBoolPreference(.fillCardsAndAddresses, $0) })))
    }
    return Settings.Group(title: nil, footer: nil, rows: rows)
  }

  /// `built` on screen: the same rows refresh in place (the pop-up keeps its view and focus), others are made again.
  private func showGroup() {
    guard let built else {
      group?.removeFromSuperview()
      group = nil
      shownShape = nil
      return needsLayout = true
    }
    let shape = Settings.shape([built])
    if let group, shape == shownShape {
      group.refresh(built)
    } else if group?.update(built) != true {
      group?.removeFromSuperview()
      let view = SettingsGroupView(app: app, group: built) { [weak self] in self?.rebuildGroup() }
      column.addSubview(view)
      group = view
    }
    shownShape = shape
    needsLayout = true
  }

  private func choose(_ tab: AutofillSection) {
    section = tab
    env.autofillSection = tab
    showSection()
  }

  private func showSection() {
    content?.removeFromSuperview()
    for (k, tab) in tabs.enumerated() { tab.isSelected = AutofillSection.allCases[k] == section }
    let view: NSView
    if let system {
      switch section {
      case .passwords: view = PasswordManager(app: app, system: system)
      case .addresses where system.autofill != nil: view = AddressManager(app: app, system: system.autofill!)
      case .cards where system.autofill != nil: view = CardManager(app: app, system: system.autofill!)
      case .addresses, .cards:
        view = SettingsPage(app: app, id: nil) { [section] in
          [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: "Saved \(section.title.lowercased()) aren't in this build yet.")])]
        }
      }
    } else {
      view = SettingsPage(app: app, id: nil) { [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: "The password manager isn't in this build.")])] }
    }
    column.addSubview(view)
    content = view
    needsLayout = true
  }

  override func layout() {
    super.layout()
    // The scroll view reaches the emboss shadow's room past the page's top and sides (design rule S7), so its clip
    // never cuts a card's shadow; everything in it sits that much in, where it was.
    let r = EmbossMetrics.shadowReach
    scroll.frame = CGRect(x: -r, y: -r, width: bounds.width + 2 * r, height: bounds.height + r)
    fade.frame = scroll.bounds
    var y: CGFloat = r
    if let group {
      let h = group.height(width: bounds.width)
      group.frame = CGRect(x: r, y: y, width: bounds.width, height: h)
      y += h + 20
    }
    if !tabs.isEmpty {
      var x: CGFloat = r
      var th: CGFloat = 0
      for tab in tabs {
        let s = tab.fittingSize
        tab.frame = CGRect(x: x, y: y, width: s.width, height: s.height)
        x += s.width + 4
        th = max(th, s.height)
      }
      y += th + 10
    }
    // The list down to the page's bottom inset, at least `minContentHeight` tall: then the page scrolls, with 24 pt of
    // room under the list for the fade to clear (a page that fits doesn't scroll, as before).
    let room = scroll.frame.height
    let height = max(Self.minContentHeight, room - y - Self.bottomInset)
    content?.frame = CGRect(x: r, y: y, width: bounds.width, height: height)
    let scrolls = y + height + Self.bottomInset > room + 0.5
    let h = max(1, room)
    fade.locations = [0, NSNumber(value: Double((h - Self.fadeRoom) / h)), 1]
    if (scroll.layer?.mask === fade) != scrolls { scroll.layer?.mask = scrolls ? fade : nil }
    column.frame = CGRect(x: 0, y: 0, width: scroll.frame.width, height: scrolls ? y + height + Self.fadeRoom : room)
    scroll.verticalScrollElasticity = scrolls ? .automatic : .none
  }
}

/// A tab of the strip: its title (semibold primary when chosen, else gray), 14 pt in, 8 above and below, on the page rows'
/// key (`SettingsRowKey`: the chosen one raised in the accent's tint, a hovered one lifted in two thirds of it, r10).
@MainActor
final class AutofillTab: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let app: AppState
  private let label = Label(labelWithString: "")
  private let key = SettingsRowKey()
  private let action: () -> Void
  private var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
  private var pressed = false
  private var tracking: NSTrackingArea?
  var isSelected = false { didSet { needsLayout = true } }
  /// The theme's accent, read by `paletteObservation`, not in `layout()`.
  private var accent: NSColor
  private var paletteObservation: StateObservation?

  init(app: AppState, title: String, action: @escaping () -> Void) {
    self.app = app
    self.action = action
    accent = app.palette.accent
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    addSubview(key)
    label.stringValue = title
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(title)
    Pointer.button(self)
    paletteObservation = StateObservation(value: { [weak app] in app?.palette.accent }, changed: { [weak self] _ in
      guard let self else { return }
      self.accent = self.app.palette.accent
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    DewType.track(label, 13, weight: isSelected ? .semibold : .regular)
    let s = label.intrinsicContentSize
    return NSSize(width: s.width - 4 + 28, height: s.height + 16)
  }

  override func layout() {
    super.layout()
    DewType.track(label, 13, weight: isSelected ? .semibold : .regular)
    label.textColor = isSelected ? .labelColor : .secondaryLabelColor
    key.frame = bounds
    key.accent = accent
    key.state = isSelected ? .chosen : hovering ? .hovered : .rest
    key.pressed = pressed
    let s = label.intrinsicContentSize
    // Its words 14 pt in: on the cards' row words above and below it.
    label.frame = CGRect(x: 14 - 2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// In the page's scroll (a page too short for its list) its hover is read from where the pointer is
  /// (`ScrollHoverRows`): a scroll moves the strip under a still pointer, and AppKit's entry and exit come late or not at all.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    ScrollHoverRows.attach(self) { [weak self] on in self?.hovering = on }
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: true) { hovering = $0 } }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { ScrollHoverRows.pointerCrossed(self, entered: false) { hovering = $0 } }
  // Pointer action: none — a button (pressed, its key goes flat)
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
}

/// The saved passwords (`PasswordManagerView`): locked until Touch ID or the Mac's password, then a search field with
/// New, Import and Export (32 pt squares), over the list ("Saved credentials", pinned) and, once one is picked or a new
/// one started, its card (460 pt) sliding in from the right (slow smooth).
@MainActor
final class PasswordManager: NSView {
  private let app: AppState
  private let system: PasswordsSystem
  /// Settings › Passwords & AutoFill's one unlock, shared with the cards (`PasswordsSystem.managerUnlock`).
  private var locked = true
  private var authenticating = false
  private let lockView: PasswordsLock
  private let activityWatch = ManagerActivityWatch()
  private var unlockObservation: StateObservation?
  private let search: PrefSearchField
  private var toolbar: [StandardButton] = []
  private var toolbarTips: [ToolTip] = []
  /// Flipped, as every frame in it is laid out top-down (a plain view put the header 10 pt above the card's bottom,
  /// under the list).
  private let card = PasswordsFlipped()
  /// The card's raised glass (one up from Settings' panel), and the toolbar squares' emboss (behind each button, so its
  /// hover fill shows on it).
  private lazy var cardGlass = SettingsRaisedCard(app: app)
  /// The hairline under the pinned header (design rule G12: no raised part inside the card).
  private let headerLine = StillLayer()
  private var toolbarGlass: [SettingsEmbossFace] = []
  private let listScroll = NSScrollView()
  private let listColumn = SettingsPage.Flipped()
  private let header = Label(labelWithString: "Saved credentials")
  /// The view holding `headerLine`, stacked under the header (a raw sublayer of the card's own layer can be restacked over
  /// it by AppKit).
  private let headerBack = PasswordsHeaderBack()
  private let empty = WrapLabel(wrappingLabelWithString: "")
  private var rows: [CredentialRow] = []
  /// The logins `rows` were drawn from (before the search).
  private var listed: [SavedCredential] = []
  private var selection: SavedCredential?
  private var creating = false
  private var detail: CredentialDetail?
  private var observation: StateObservation?
  /// Dew's own passkeys: their header, rows and card.
  private let passkeyHeader = Label(labelWithString: "Passkeys")
  private let passkeyHeaderLine = StillLayer()
  private var passkeyRows: [PasskeyRow] = []
  /// A row in the list by what it shows, logins and passkeys alike: the hover's key.
  enum ListKey: Hashable {
    case login(String)
    case passkey(Data)
  }
  /// The row under the pointer, a login's or a passkey's (`ScrollHover`): AppKit's entry and exit for a row a scroll
  /// moves under or out from under a still pointer come late, out of order or not at all, so a scroll and a row's own
  /// entry or exit read it from where the pointer is.
  private lazy var hover: ScrollHover<ListKey> = ScrollHover(listScroll, row: { [weak self] sample in
    guard let self else { return nil }
    return sample.row(in: self.rows)?.listKey ?? sample.row(in: self.passkeyRows)?.listKey
  }, changed: { [weak self] old, new in
    guard let self else { return }
    for row in self.rows where row.listKey == old || row.listKey == new { row.setHover(row.listKey == new) }
    for row in self.passkeyRows where row.listKey == old || row.listKey == new { row.setHover(row.listKey == new) }
  })
  /// The passkey whose card shows, kept in `PasswordsSystem.selectedPasskeyID`.
  private var selectedPasskey: Passkey? {
    didSet { if system.selectedPasskeyID != selectedPasskey?.id { system.selectedPasskeyID = selectedPasskey?.id } }
  }
  private var selectionObservation: StateObservation?
  private var passkeyDetail: PasskeyDetail?
  private var passkeyObservation: StateObservation?
  /// The card on the right: a login's or a passkey's.
  private var openCard: NSView? { detail ?? passkeyDetail }
  /// The theme's colors, read by `paletteObservation`, not in `layout()`; its rows and card get them from here.
  private var colors: PaletteColors
  private var paletteObservation: StateObservation?
  /// The commands' favicon cache (read once: the rows draw from it).
  private let imageCache: CommandImageCache?

  init(app: AppState, system: PasswordsSystem) {
    self.app = app
    self.system = system
    colors = PaletteColors(app.palette)
    imageCache = app.commandSystem?.imageCache
    lockView = PasswordsLock(app: app)
    search = PrefSearchField(app: app, placeholder: "Search passwords")
    super.init(frame: .zero)
    wantsLayer = true
    lockView.unlock = { [weak self] in self?.unlock() }
    lockView.authenticator = { [weak system] in system?.authenticator }
    lockView.touchIDUnlocked = { [weak self] in self?.unlockedByTouchID() }
    addSubview(lockView)
    search.changed = { [weak self] in self?.rebuildList() }
    addSubview(search)
    for (icon, label) in [("plus", "New credential"), ("square.and.arrow.down", "Import passwords from a CSV file"),
                          ("square.and.arrow.up", "Export passwords to a CSV file")] {
      let button = StandardButton()
      // No shrink on the press: its emboss (`SettingsEmbossFace`) lies beside it and can't shrink with it.
      button.scaleAmount = nil
      button.content.wantsLayer = true
      let glyph = StillLayer()
      glyph.name = icon
      button.content.layer?.addSublayer(glyph)
      button.setAccessibilityLabel(label)
      toolbarTips.append(ToolTip(on: button, app: app, text: { label }))  // `.dewToolTip(help)`
      button.hoveredColor = NSColor.labelColor.opacity(0.06)
      toolbar.append(button)
      let glass = SettingsEmbossFace()
      toolbarGlass.append(glass)
      addSubview(glass)
      addSubview(button)
    }
    toolbar[0].action = { [weak self] in self?.startNew() }
    toolbar[1].action = { [weak self] in
      Task { @MainActor in
        guard let env = self?.system.env else { return }
        await SigmaOSPasswordImportFlow.presentImportSheet(env: env)
      }
    }
    toolbar[2].action = { [weak self] in self?.system.exportPasswords() }
    card.wantsLayer = true
    card.layer?.cornerRadius = 10
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    addSubview(card)
    // Beside the card, under it, not in it: the card clips its list, which cut the glass's emboss shadow.
    addSubview(cardGlass, positioned: .below, relativeTo: card)
    listScroll.drawsBackground = false
    listScroll.hasVerticalScroller = false
    listScroll.documentView = listColumn
    card.addSubview(listScroll)
    _ = hover
    listColumn.wantsLayer = true
    DewType.track(empty, 13)
    listColumn.addSubview(empty)
    // The pinned header sits over the scrolling list.
    DewType.track(header, 15, weight: .semibold)
    card.addSubview(header)
    headerBack.wantsLayer = true
    headerBack.layer?.addSublayer(headerLine)
    card.addSubview(headerBack, positioned: .below, relativeTo: header)
    DewType.track(passkeyHeader, 15, weight: .semibold)
    listColumn.layer?.addSublayer(passkeyHeaderLine)
    listColumn.addSubview(passkeyHeader)
    // A passkey picked from outside the list (the shared selection): its card opens.
    selectionObservation = StateObservation(value: { [weak self] in self?.system.selectedPasskeyID }, changed: { [weak self] _ in
      guard let self else { return }
      let id = self.system.selectedPasskeyID
      guard id != self.selectedPasskey?.id else { return }
      if let id, let passkey = self.system.allPasskeys().first(where: { $0.id == id }) {
        self.pick(passkey)
      } else if id == nil, self.selectedPasskey != nil {
        self.selectedPasskey = nil
        self.close(animated: true)
        self.rebuildList()
      }
    })
    passkeyObservation = StateObservation(value: { [weak self] in self?.system.passkeysRevision }, changed: { [weak self] _ in
      guard let self else { return }
      // A passkey that's gone closes its card.
      if let p = self.selectedPasskey, !self.system.allPasskeys().contains(where: { $0.id == p.id }) {
        self.selectedPasskey = nil
        self.close(animated: true)
      }
      self.rebuildList()
    })
    observation = StateObservation(value: { [weak self] in self?.system.controller.revision }, changed: { [weak self] _ in
      guard let self else { return }
      // A login that's gone closes its card.
      if let s = self.selection, !self.all.contains(where: { $0.id == s.id }) { self.close(animated: true) }
      // A read that found the same logins (each unlock reads afresh) keeps the rows: drawing them again under a click
      // that had started lost it.
      guard self.all != self.listed else { return }
      self.rebuildList()
    })
    paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      self.colors = colors
      for row in self.rows { row.accent = colors.accent }
      for row in self.passkeyRows { row.accent = colors.accent }
      self.detail?.colors = colors
      self.passkeyDetail?.colors = colors
      self.needsLayout = true
    }
    activityWatch.activity = { [weak system] in system?.managerActivity() }
    addSubview(activityWatch)
    // The shared unlock expired (5 idle minutes, sleep, a locked screen) or the cards' opened it: show the lock or the list.
    unlockObservation = StateObservation(value: { [weak system] in system?.managerUnlocked }, changed: { [weak self] _ in
      guard let self else { return }
      self.locked = !self.system.managerUnlocked
      self.showLocked()
    })
    rebuildList()
    locked = !system.managerOpensUnlocked()
    // Opened locked: Touch ID waits in the lock, or (where it can't) the sheet asks at once.
    if locked { lockView.promptsOnFirstShow = true } else { system.managerUnlock.touch() }
    showLocked()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var all: [SavedCredential] {
    system.controller.allCredentials().sorted { ($0.prettyHostWithLabel, $0.username) < ($1.prettyHostWithLabel, $1.username) }
  }

  private var visible: [SavedCredential] {
    let terms = search.text.lowercased().replacingOccurrences(of: ".", with: " ").split(separator: " ").map(String.init)
    guard !terms.isEmpty else { return all }
    return all.filter { credential in
      let keywords = "\(credential.label) \(credential.prettyHost) \(credential.username)".lowercased()
      return terms.allSatisfy(keywords.contains)
    }
  }

  /// Dew's own passkeys, matched by the same search (site, user name, display name).
  private var visiblePasskeys: [Passkey] {
    let all = system.allPasskeys().sorted { ($0.rpID, $0.accountName) < ($1.rpID, $1.accountName) }
    let terms = search.text.lowercased().replacingOccurrences(of: ".", with: " ").split(separator: " ").map(String.init)
    guard !terms.isEmpty else { return all }
    return all.filter { passkey in
      let keywords = "\(passkey.rpID) \(passkey.userName) \(passkey.displayName)".lowercased()
      return terms.allSatisfy(keywords.contains)
    }
  }

  private func unlock() {
    guard locked, !authenticating else { return }
    authenticating = true
    lockView.authenticating = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      let ok = await self.system.unlockManager(reason: "access your saved passwords")
      // The list first: the lock hidden before it stops waiting on the sheet, so no Touch ID wait starts in it.
      if ok { self.didUnlock() }
      self.authenticating = false
      self.lockView.authenticating = false
    }
  }

  /// Touch ID in the lock recognized a finger: the shared unlock opens, as after the sheet.
  private func unlockedByTouchID() {
    guard locked, !authenticating else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      await self.system.managerUnlockedByTouchID()
      if self.system.managerUnlocked { self.didUnlock() }
    }
  }

  private func didUnlock() {
    // Read the logins afresh: an earlier refused read (a locked keychain) is retried now, not after its delay.
    system.controller.storeDidChange()
    system.passkeysDidChange()
    locked = false
    showLocked()
  }

  private func showLocked() {
    lockView.isHidden = !locked
    for v in [search as NSView, card, cardGlass] + toolbar + toolbarGlass { v.isHidden = locked }
    needsLayout = true
  }

  private func rebuildList() {
    for r in rows { r.removeFromSuperview() }
    let all = self.all
    listed = all
    let shown = visible
    empty.isHidden = !shown.isEmpty
    empty.stringValue = all.isEmpty ? "No saved passwords yet. Sign in to websites, or import passwords from another browser." : "No matches"
    rows = shown.map { credential in
      CredentialRow(credential: credential, isSelected: selection == credential && !creating, accent: colors.accent,
                        imageCache: imageCache) { [weak self] in self?.pick(credential) }
    }
    let crossed: () -> Void = { [weak self] in self?.hover.sync() }
    for r in rows {
      // A row made again keeps the hover it had.
      r.setHover(hover.current == r.listKey)
      r.pointerCrossed = crossed
      listColumn.addSubview(r)
      ViewAnchors.tag(r, "passwords.row")
    }
    for r in passkeyRows { r.removeFromSuperview() }
    passkeyRows = visiblePasskeys.map { passkey in
      PasskeyRow(passkey: passkey, isSelected: selectedPasskey?.id == passkey.id, accent: colors.accent,
                 imageCache: imageCache) { [weak self] in self?.pick(passkey) }
    }
    for r in passkeyRows {
      r.setHover(hover.current == r.listKey)
      r.pointerCrossed = crossed
      listColumn.addSubview(r)
    }
    passkeyHeader.isHidden = passkeyRows.isEmpty
    passkeyHeaderLine.isHidden = passkeyRows.isEmpty
    needsLayout = true
    // Rows made again under a still pointer: the hover is read again once they're laid out.
    hover.syncSoon()
  }

  private func pick(_ passkey: Passkey) {
    creating = false
    selection = nil
    if selectedPasskey?.id == passkey.id {
      selectedPasskey = nil
      close(animated: true)
    } else {
      selectedPasskey = passkey
      openPasskey(passkey)
    }
    rebuildList()
  }

  private func openPasskey(_ passkey: Passkey) {
    let wasOpen = openCard != nil
    detail?.removeFromSuperview()
    detail = nil
    passkeyDetail?.removeFromSuperview()
    let view = PasskeyDetail(system: system, passkey: passkey, colors: colors, imageCache: imageCache) { [weak self] in
      guard let self else { return }
      self.selectedPasskey = nil
      self.close(animated: true)
      self.rebuildList()
    }
    card.addSubview(view)
    passkeyDetail = view
    layoutCard()
    if !wasOpen { slideIn(view) }
  }

  private func pick(_ credential: SavedCredential) {
    creating = false
    selectedPasskey = nil
    if selection == credential {
      selection = nil
      close(animated: true)
    } else {
      selection = credential
      open(original: credential)
    }
    rebuildList()
  }

  private func startNew() {
    creating = true
    selection = nil
    selectedPasskey = nil
    open(original: nil)
    rebuildList()
  }

  private func open(original: SavedCredential?) {
    let wasOpen = openCard != nil
    passkeyDetail?.removeFromSuperview()
    passkeyDetail = nil
    detail?.removeFromSuperview()
    let view = CredentialDetail(app: app, system: system, original: original, colors: colors, imageCache: imageCache) { [weak self] saved in
      guard let self else { return }
      self.creating = false
      self.selection = saved
      if let saved { self.open(original: saved) } else { self.close(animated: true) }
      self.rebuildList()
    }
    card.addSubview(view)
    detail = view
    layoutCard()
    if !wasOpen { slideIn(view) }
  }

  /// Comes in from the right edge, fading in (`.move(edge: .trailing).combined(with: .opacity)`, slow smooth), the list
  /// narrowing beside it.
  private func slideIn(_ view: NSView) {
    if let layer = view.layer {
      let animation = AnimationPolicy.app(.slowSmooth)
      let end = view.frame
      view.frame = end.offsetBy(dx: card.bounds.width - end.minX, dy: 0)
      layer.opacity = 0
      LayerMotion.set(view, frame: end, animation: animation)
      LayerMotion.set(layer, "opacity", to: 1, animation: animation)
    }
  }

  private func close(animated: Bool) {
    guard let view = openCard else { return }
    detail = nil
    passkeyDetail = nil
    let animation = animated ? AnimationPolicy.app(.slowSmooth) : nil
    guard let animation, let layer = view.layer else {
      view.removeFromSuperview()
      layoutCard()
      return
    }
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
    let scale = window?.backingScaleFactor ?? 2
    lockView.frame = bounds
    // The toolbar: the search field and three 32 pt squares, 6 pt apart; 10 pt over the card.
    let fs = search.fittingSize
    let bar = max(32, fs.height)
    var x = bounds.width
    for (button, glass) in zip(toolbar, toolbarGlass).reversed() {
      x -= 32
      button.frame = CGRect(x: x, y: (bar - 32) / 2, width: 32, height: 32)
      glass.frame = button.frame
      button.radius = 5
      x -= 6
      if let glyph = button.content.layer?.sublayers?.first, let name = glyph.name,
         let g = SymbolImages.image(name, pointSize: 13, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
        g.apply(to: glyph)
        glyph.frame = CGRect(x: (32 - g.size.width) / 2, y: (32 - g.size.height) / 2, width: g.size.width, height: g.size.height)
      }
    }
    search.frame = CGRect(x: 0, y: (bar - fs.height) / 2, width: max(0, x), height: fs.height)
    barHeight = bar
    layoutCard()
  }

  /// The list's inset in the card: its rows (r6) 4 pt in from the card's r10, so their corners are concentric; their
  /// words, and the header's, 14 pt in, on the cards' row words above.
  private static let listInset: CGFloat = 4

  /// The toolbar's height as last laid out: the card starts 10 pt under it.
  private var barHeight: CGFloat = 32

  private func layoutCard(animation: Animation? = nil) {
    let appearance = effectiveAppearance
    // The whole room under the toolbar, as the addresses' and cards' lists have it (its rows scroll in it).
    card.frame = CGRect(x: 0, y: barHeight + 10, width: bounds.width, height: max(0, bounds.height - barHeight - 10))
    cardGlass.frame = card.frame
    let inner = card.bounds.insetBy(dx: Self.listInset, dy: 0)
    // At most 460 pt and 62 % of the card, so the list keeps room in Settings' 671 pt page.
    let detailSize = min(460, floor(inner.width * 0.62))
    let detailWidth: CGFloat = openCard == nil ? 0 : detailSize + 10
    // The list starts under the pinned header: its rows scroll out of sight at the header's bottom edge, never under its
    // glass, which is see-through to them.
    let hs = header.intrinsicContentSize
    let listTop = 10 + hs.height + 20 + 3
    let listRect = CGRect(x: inner.minX, y: listTop, width: max(0, inner.width - detailWidth), height: max(0, card.bounds.height - listTop))
    LayerMotion.set(listScroll, frame: listRect, animation: animation)
    if let openCard {
      openCard.frame = CGRect(x: listRect.maxX + 10, y: 10, width: detailSize, height: max(0, card.bounds.height - 20))
    }
    // The header: 10 pt from the top, 10 pt in, title 3 semibold, a hairline under it (design rule G7).
    header.textColor = .labelColor
    let headerRect = CGRect(x: listRect.minX, y: 10, width: listRect.width, height: hs.height + 20)
    headerBack.frame = card.bounds
    LayerMotion.set(headerLine, frame: CGRect(x: headerRect.minX + 10, y: headerRect.maxY, width: max(0, headerRect.width - 20), height: 1),
                    animation: animation)
    headerLine.backgroundColor = SettingsHairline.color(in: appearance)
    header.frame = CGRect(x: headerRect.minX + 10 - 2, y: headerRect.minY + 10, width: hs.width, height: hs.height)
    // The rows under it, 3 pt apart.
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
    // "Passkeys" (a header of the same look, with its hairline (design rule G7), not pinned) and their rows, once there
    // are any.
    if !passkeyRows.isEmpty {
      passkeyHeader.textColor = .labelColor
      let ps = passkeyHeader.intrinsicContentSize
      let rect = CGRect(x: 0, y: y + 10, width: w, height: ps.height + 20)
      passkeyHeaderLine.frame = CGRect(x: rect.minX + 10, y: rect.maxY, width: max(0, rect.width - 20), height: 1)
      passkeyHeaderLine.backgroundColor = SettingsHairline.color(in: appearance)
      passkeyHeader.frame = CGRect(x: rect.minX + 10 - 2, y: rect.minY + 10, width: ps.width, height: ps.height)
      y = rect.maxY + 3
      for r in passkeyRows {
        let h = r.height
        r.frame = CGRect(x: 0, y: y, width: w, height: h)
        y += h + 3
      }
    }
    listColumn.frame = CGRect(x: 0, y: 0, width: w, height: max(listRect.height, y))
  }
}

/// "Passwords are locked" (`lockView`), centered on the lock's glass: the hero, 16 pt, the title (15 semibold), 6 pt, one
/// line saying the way in (13, secondary), 20 pt, its button. Where the Mac can answer with Touch ID in the lock itself
/// (`EmbeddedTouchID`) the hero is the system's Touch ID glyph (64 pt, the system's own color), waiting for a touch
/// while the lock shows (no macOS sheet), and the button is Use Password (a secondary button): the system's sheet.
/// Elsewhere the hero is the lock's own symbol in secondary ink and the button is Unlock (the main action), which asks
/// with the system's sheet (Touch ID, Apple Watch or the account password).
@MainActor
final class PasswordsLock: NSView {
  private let app: AppState
  /// The lock's symbol, the hero where Touch ID can't answer.
  private let symbolLayer = StillLayer()
  /// The lock's raised glass (one up from Settings' panel).
  private lazy var glass = SettingsRaisedCard(app: app)
  private let title: NSTextField
  private let text: NSTextField
  private let symbol: String
  /// What the lock keeps ("passwords", "cards"): its Touch ID line names it.
  private let items: String
  /// Unlock: the sheet, where Touch ID can't answer in the lock.
  private var button: PromptCard.ActionButton?
  /// Use Password: the sheet, beside Touch ID (a secondary button).
  private var passwordButton: PromptCard.ActionButton?
  /// The system's sheet (Unlock, Use Password); its owner sets `authenticating` while it shows.
  var unlock: (() -> Void)?
  /// Who answers Touch ID in the lock (`PasswordsAuthenticating.embeddedTouchID`); nil: the sheet only.
  var authenticator: () -> (any PasswordsAuthenticating)? = { nil }
  /// A finger was recognized in the lock's glyph.
  var touchIDUnlocked: (() -> Void)?
  /// The words Touch ID is asked with (macOS keeps them; the glyph shows none).
  var reason = "access your saved passwords"
  /// The first time the lock shows, where Touch ID can't answer in it, it asks with the sheet at once (a list opened
  /// locked); a lock that comes back on an open list waits for Unlock.
  var promptsOnFirstShow = false
  var authenticating = false {
    didSet {
      for b in [button, passwordButton].compactMap({ $0 }) {
        b.alphaValue = authenticating ? 0.5 : 1
        b.isEnabled = !authenticating
      }
      wait.paused = authenticating
    }
  }

  /// Touch ID in the lock (the glyph and Use Password), or Unlock alone.
  var usesTouchID: Bool { wait.usesTouchID }
  /// The lock's Touch ID wait (`TouchIDWait`, shared with the sign-in cards).
  private lazy var wait: TouchIDWait = {
    let wait = TouchIDWait(host: self, controlSize: .regular)
    wait.authenticator = { [weak self] in self?.authenticator() }
    wait.reason = { [weak self] in self?.reason ?? "" }
    wait.onRecognized = { [weak self] in self?.touchIDUnlocked?() }
    wait.onChange = { [weak self] in self?.showWayIn() }
    wait.onArmed = { [weak self] armed in
      guard let self else { return }
      let first = self.promptsOnFirstShow
      self.promptsOnFirstShow = false
      if armed == .unavailable, first { self.askWithSheet() }
    }
    return wait
  }()
  private var shownGlyph: NSView?

  /// The line under the title: Touch ID's (it names what the lock keeps) while the lock offers it.
  static func touchIDText(_ items: String) -> String { "Use Touch ID to view your saved \(items)." }
  static let passwordText = "Unlock with your Mac password."
  /// The line the lock shows now.
  var sentence: String { text.stringValue }

  /// The cards' lock says "Cards are locked", with a card where Touch ID can't answer.
  init(app: AppState, symbol: String = "key.fill", title: String = "Passwords are locked", items: String = "passwords") {
    self.app = app
    self.symbol = symbol
    self.items = items
    self.title = Label(labelWithString: title)
    self.text = Label(labelWithString: Self.passwordText)
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(glass)
    symbolLayer.contentsGravity = .center
    layer?.addSublayer(symbolLayer)
    DewType.track(self.title, 15, weight: .semibold)
    self.title.alignment = .center
    addSubview(self.title)
    DewType.track(self.text, 13)
    self.text.alignment = .center
    self.text.lineBreakMode = .byTruncatingTail
    addSubview(self.text)
    let unlockButton = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Unlock", role: .mainAction,
                                                                                  testID: "passwords.lock.unlock",
                                                                                  shortcutEnabled: false) { [weak self] in
      self?.askWithSheet()
    })
    addSubview(unlockButton)
    button = unlockButton
    let password = PromptCard.ActionButton(app: app, raised: true, spec: .init(title: "Use Password", role: .cancelAction,
                                                                               testID: "passwords.lock.usePassword",
                                                                               shortcutEnabled: false) { [weak self] in
      self?.askWithSheet()
    })
    addSubview(password)
    passwordButton = password
    showWayIn()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func askWithSheet() {
    guard !authenticating else { return }
    wait.stop()
    unlock?()
  }

  // MARK: Touch ID in the lock

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    wait.hostWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    wait.hostDidMoveToWindow()
  }

  override func viewDidHide() {
    super.viewDidHide()
    wait.hostDidHide()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    wait.hostDidUnhide()
  }

  /// Starts a Touch ID wait while the lock shows (`TouchIDWait.arm`); where Touch ID can't answer, a list opened locked
  /// asks with the sheet at once.
  func armTouchID() { wait.arm() }

  /// The glyph (live while a wait is going, at rest between waits) with Use Password, or the lock's symbol with Unlock.
  private func showWayIn() {
    let glyph: NSView? = wait.glyph
    if glyph !== shownGlyph {
      shownGlyph?.removeFromSuperview()
      if let glyph {
        addSubview(glyph)
        ViewAnchors.tag(glyph, "passwords.lock.touchID")
      }
      shownGlyph = glyph
    }
    button?.isHidden = usesTouchID
    passwordButton?.isHidden = !usesTouchID
    symbolLayer.isHidden = usesTouchID
    let sentence = usesTouchID ? Self.touchIDText(items) : Self.passwordText
    if text.stringValue != sentence { text.stringValue = sentence }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    glass.frame = bounds
    title.textColor = .labelColor
    text.textColor = .secondaryLabelColor
    let hero = TouchIDGlyph.size(for: .regular)
    let ts = title.intrinsicContentSize
    let xs = text.intrinsicContentSize
    let shownButton = usesTouchID ? passwordButton : button
    let words = Label(labelWithString: usesTouchID ? "Use Password" : "Unlock")
    DewType.track(words, 13, weight: .semibold)
    // Design rule K3: a card's button is at least 128 wide.
    let bw = max(128, ceil(words.intrinsicContentSize.width) + 30)
    let total = hero + 16 + ts.height + 6 + xs.height + 20 + PromptCard.ActionButton.height
    var y = ((bounds.height - total) / 2).rounded()
    if usesTouchID, let glyph = shownGlyph {
      glyph.frame = CGRect(x: ((bounds.width - hero) / 2).rounded(), y: y, width: hero, height: hero)
    } else if let g = SymbolImages.image(symbol, pointSize: 40, color: .secondaryLabelColor, appearance: appearance, scale: scale) {
      g.apply(to: symbolLayer)
      symbolLayer.frame = CGRect(x: ((bounds.width - hero) / 2).rounded(), y: y, width: hero, height: hero)
    }
    y += hero + 16
    title.frame = CGRect(x: ((bounds.width - ts.width) / 2).rounded(), y: y, width: ts.width, height: ts.height)
    y += ts.height + 6
    let tw = min(xs.width, bounds.width - 40)
    text.frame = CGRect(x: ((bounds.width - tw) / 2).rounded(), y: y, width: tw, height: xs.height)
    y += xs.height + 20
    shownButton?.frame = CGRect(x: ((bounds.width - bw) / 2).rounded(), y: y, width: bw, height: PromptCard.ActionButton.height)
  }
}

/// A saved login in the list (`CredentialRow`): its site's icon (20 pt), the site with its label (body medium) over the
/// username (caption, gray), 10 pt in; the accent at 40 % when picked, 24 % while hovered, r6.
@MainActor
final class CredentialRow: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  // No first mouse: the click that makes the window key doesn't select it (the first-click spec's tap areas). Its words
  // are its own: a label says yes to that click and hands it on.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  private let credential: SavedCredential
  private let isSelected: Bool
  private let action: () -> Void
  /// The theme's accent, set by the list (`layout()` reads no palette).
  var accent: NSColor { didSet { if accent != oldValue { needsLayout = true } } }
  private let imageCache: CommandImageCache?
  private let icon = StillLayer()
  private let site = Label(labelWithString: "")
  private let user = Label(labelWithString: "")
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The pointer came onto or off this row: the list reads the hover again from where it is (`ScrollHover`).
  var pointerCrossed: (() -> Void)?
  /// The row's key in the list's hover.
  var listKey: PasswordManager.ListKey { .login(credential.id) }

  init(credential: SavedCredential, isSelected: Bool, accent: NSColor, imageCache: CommandImageCache?, action: @escaping () -> Void) {
    self.credential = credential
    self.isSelected = isSelected
    self.action = action
    self.accent = accent
    self.imageCache = imageCache
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 6
    layer?.cornerCurve = .continuous
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(site, 13, weight: .medium)
    site.stringValue = credential.prettyHostWithLabel
    site.lineBreakMode = .byTruncatingTail
    addSubview(site)
    DewType.track(user, 11)
    user.stringValue = credential.username
    user.lineBreakMode = .byTruncatingTail
    addSubview(user)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(credential.prettyHostWithLabel)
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
    let spec: IconSpec = URL(string: "https://\(credential.host)").map { .favicon(page: $0, fallback: "key.fill") } ?? .symbol("key.fill")
    if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 13, size: 20, height: 20), cache: imageCache, offline: false,
                                      appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: 10, dy: (bounds.height - 20) / 2)
    }
    site.textColor = .labelColor
    user.textColor = .secondaryLabelColor
    let ss = site.intrinsicContentSize
    let us = user.intrinsicContentSize
    let x: CGFloat = 10 + 20 + 10
    let w = max(0, bounds.width - x - 10 + 4)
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

/// A login's card (`CredentialDetailView`): its site's icon (30 pt) and "site (label or username)" (headline), Website,
/// Username, Password (with the generator while editing) and Label (while editing), each in a field with a copy button;
/// the one-time code (the login's current code, ticking, and the seconds it has left, while viewing; while editing, a
/// setup key or `otpauth://` link pasted in adds or replaces it, and the minus button takes it away); the status line;
/// Delete (→ "Delete permanently") / Cancel / Edit | Save; 20 pt in, on the background with the panel's outline and
/// shadow.
@MainActor
final class CredentialDetail: NSView, NSTextFieldDelegate, NSPopoverDelegate {
  private let app: AppState
  private let system: PasswordsSystem
  private let original: SavedCredential?
  private let onSaved: (SavedCredential?) -> Void
  private var editing: Bool
  private var host: String
  private var username: String
  private var label: String
  private var password: String
  private var status: String?
  private var deleteIntention = false
  /// The login's one-time code seed, read with its password; and, while editing, a new one pasted in or a removal.
  private var seed: OneTimeCodeSeed?
  private var codeInput = ""
  private var removingCode = false
  /// The code row's seconds left (`.caption`, secondary), and the minus button that takes a saved code away while editing.
  private let codeSeconds = Label(labelWithString: "")
  private let removeCode = BasicButton(symbol: "minus.circle")
  private let removeCodeFill = SettingsFieldFill()
  private var removeCodeTip: ToolTip?
  /// Ticks the code while it shows (`TimelineView(.periodic(by: 1))`).
  private var codeTicker: Timer?
  private let icon = StillLayer()
  private let heading = Label(labelWithString: "")
  private let statusLabel = Label(labelWithString: "")
  private let warning = Label(labelWithString: "This can't be undone.")
  private var fields: [Field] = []
  private let generator = BasicButton(symbol: "slider.horizontal.3")
  private var generatorTip: ToolTip?
  /// `.dewToolTip(title, side: .leading)` on a field's icon, "Copy …" on its copy button.
  private var iconHosts: [String: NSView] = [:]
  private var fieldTips: [ToolTip] = []
  private let generatorFill = SettingsFieldFill()
  /// The hairline between the list and this part of the card (design rule G12: no raised card inside a card).
  private let divider = StillLayer()
  private var buttons: [StandardButton] = []
  private var popover: DewPopover?
  /// Dew Agent's sign-ins with a saved login, while it isn't being edited (`CredentialDetailView`'s row under the fields),
  /// in a build with it (`SettingsExtras.loginRow`).
  private var dewAgentRow: (any LoginCardRow)?
  /// The theme's colors, set by the manager (`layout()` reads no palette); Edit | Save takes the accent.
  var colors: PaletteColors {
    didSet {
      guard colors != oldValue else { return }
      if let save = buttons.last { save.color = colors.accent.opacity(0.3); save.hoveredColor = colors.accent.opacity(0.2) }
      dewAgentRow?.accent = colors.accent
      needsLayout = true
    }
  }
  private let imageCache: CommandImageCache?

  private struct Field {
    let key: String
    let icon: CALayer
    /// The field's flat fill (`SettingsFieldFill`).
    let chrome: SettingsFieldFill
    let text: NSTextField
    let copy: BasicButton
  }

  init(app: AppState, system: PasswordsSystem, original: SavedCredential?, colors: PaletteColors, imageCache: CommandImageCache?,
       onSaved: @escaping (SavedCredential?) -> Void) {
    self.app = app
    self.system = system
    self.original = original
    self.onSaved = onSaved
    self.colors = colors
    self.imageCache = imageCache
    editing = original == nil
    host = original?.host ?? ""
    username = original?.username ?? ""
    label = original?.label ?? ""
    password = original.flatMap { try? system.controller.store.password(host: $0.host, username: $0.username) } ?? ""
    seed = original.flatMap { try? system.controller.store.oneTimeCode(host: $0.host, username: $0.username) }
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
    addSubview(generatorFill)
    generator.action = { [weak self] in self?.toggleGenerator() }
    generator.setAccessibilityLabel("Generate secure password")
    generatorTip = ToolTip(on: generator, app: app, text: { "Generate secure password" })
    addSubview(generator)
    DewType.track(codeSeconds, 11, design: .monospacedDigit)
    addSubview(codeSeconds)
    addSubview(removeCodeFill)
    removeCode.action = { [weak self] in
      guard let self else { return }
      self.removingCode = true
      self.codeInput = ""
      self.rebuild()
    }
    removeCode.setAccessibilityLabel("Remove the one-time code")
    removeCodeTip = ToolTip(on: removeCode, app: app, text: { "Remove the one-time code" })
    addSubview(removeCode)
    ViewAnchors.tag(self, "passwords.detail")
    rebuild()
  }

  /// The code ticks while it shows in a window; off the screen the ticker stops.
  private func syncTicker() {
    let wanted = !codeSeconds.isHidden && window != nil
    guard wanted != (codeTicker != nil) else { return }
    codeTicker?.invalidate()
    codeTicker = nil
    guard wanted else { return }
    let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
      // Freed while still in a window: the ticker stops with it.
      guard let self else { timer.invalidate(); return }
      MainActor.assumeIsolated { self.needsLayout = true }
    }
    RunLoop.main.add(ticker, forMode: .common)
    codeTicker = ticker
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    syncTicker()
  }

  private static let codeKey = "One-time code"
  /// A saved code that isn't being taken away.
  private var savedCode: Bool { seed != nil && !removingCode }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The fields and buttons for the current mode (read-only until Edit).
  private func rebuild() {
    for f in fields {
      f.icon.removeFromSuperlayer()
      f.chrome.removeFromSuperview()
      f.text.removeFromSuperview()
      f.copy.removeFromSuperview()
    }
    fields = []
    iconHosts.values.forEach { $0.removeFromSuperview() }
    iconHosts = [:]
    fieldTips = []
    var specs: [(String, String, String, String, Bool)] = [
      ("Website", "globe", "website", host, false), ("Username", "person.fill", "username", username, false),
      ("Password", "key.horizontal.fill", "password", password, true),
    ]
    if editing { specs.append(("Label", "tag.fill", "label (optional)", label, false)) }
    // Secure while editing, as the password is: a setup key is as good as the code. Viewing, no saved code: no row.
    if editing {
      specs.append((Self.codeKey, "lock.rotation", savedCode ? "paste a new setup key to replace it" : "setup key or otpauth:// link (optional)",
                    codeInput, true))
    } else if seed != nil {
      specs.append((Self.codeKey, "lock.rotation", "", "", false))
    }
    for (title, symbol, placeholder, value, secure) in specs {
      let iconLayer = StillLayer()
      iconLayer.name = symbol
      layer?.addSublayer(iconLayer)
      let chrome = SettingsFieldFill()
      addSubview(chrome)
      let text: NSTextField
      if title == Self.codeKey && !editing {
        // Not selectable: ⌘C would put the code on the pasteboard as plain text, not as the copy button's secret.
        text = Label(labelWithString: "")
        text.isSelectable = false
        text.setAccessibilityIdentifier("passwords.detail.code")
      } else if secure && !editing {
        text = Label(labelWithString: value.isEmpty ? "" : String(repeating: "•", count: min(value.count, 16)))
      } else if secure {
        text = NSSecureTextField()
      } else if editing {
        text = NSTextField()
      } else {
        text = Label(labelWithString: value)
        text.isSelectable = true
        text.lineBreakMode = .byTruncatingTail
      }
      if editing {
        text.isBordered = false
        text.drawsBackground = false
        text.focusRingType = .none
        text.placeholderString = placeholder
        text.stringValue = value
        text.delegate = self
        text.identifier = NSUserInterfaceItemIdentifier(title)
      }
      text.font = title == Self.codeKey && !editing ? DewType.font(13, design: .monospacedDigit) : DewType.font(13)
      addSubview(text)
      let copy = BasicButton(symbol: "doc.on.doc")
      copy.action = { [weak self] in self?.copyValue(title, secret: secure || title == Self.codeKey) }
      copy.setAccessibilityLabel("Copy \(title.lowercased())")
      addSubview(copy)
      fieldTips.append(ToolTip(on: copy, app: app, text: { "Copy \(title.lowercased())" }))
      let host = NSView()
      addSubview(host)
      iconHosts[title] = host
      fieldTips.append(ToolTip(on: host, app: app, text: { title }, side: .leading))
      fields.append(Field(key: title, icon: iconLayer, chrome: chrome, text: text, copy: copy))
    }
    generator.isHidden = !editing
    generatorFill.isHidden = !editing
    removeCode.isHidden = !(editing && savedCode)
    removeCodeFill.isHidden = removeCode.isHidden
    codeSeconds.isHidden = editing || seed == nil
    syncTicker()
    dewAgentRow?.removeFromSuperview()
    dewAgentRow = nil
    if let original, !editing,
       let row = AppExtras.settings?.loginRow(system: system, credential: original, accent: colors.accent, changed: { [weak self] in
         self?.needsLayout = true
       }) {
      addSubview(row)
      dewAgentRow = row
    }
    for b in buttons { b.removeFromSuperview() }
    buttons = []
    if editing {
      if original != nil {
        buttons.append(button(deleteIntention ? "Delete permanently" : "Delete", color: .mildDanger) { [weak self] in self?.delete() })
      }
      buttons.append(button("Cancel", color: .secondaryLabelColor) { [weak self] in self?.cancel() })
      ViewAnchors.tag(buttons[buttons.count - 1], "passwords.detail.cancel")
    }
    buttons.append(button(editing ? "Save" : "Edit", color: colors.accent) { [weak self] in self?.save() })
    ViewAnchors.tag(buttons[buttons.count - 1], "passwords.detail.edit")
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

  private func value(_ key: String) -> String {
    switch key {
    case "Website": return host
    case "Username": return username
    case "Password": return password
    case Self.codeKey: return editing ? codeInput : seed.map { $0.code(at: Date()) } ?? ""
    default: return label
    }
  }

  func controlTextDidChange(_ obj: Notification) {
    guard let field = obj.object as? NSTextField, let key = field.identifier?.rawValue else { return }
    switch key {
    case "Website": host = field.stringValue
    case "Username": username = field.stringValue
    case "Password": password = field.stringValue
    case Self.codeKey: codeInput = field.stringValue
    default: label = field.stringValue
    }
    needsLayout = true
  }

  /// A password goes on the clipboard concealed and for this Mac only (`copySecretToPasteboard`, SecretClipboard).
  private func copyValue(_ key: String, secret: Bool) {
    if secret { system.context.copySecretToPasteboard(value(key)) } else { system.context.copyToPasteboard(value(key)) }
    system.context.showToast(ToastRequest(title: "\(key) copied!", icon: "clipboard.fill", importance: .critical))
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
    let pasted = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    let newSeed = pasted.isEmpty ? nil : OneTimeCodeSeed.parse(pasted)
    if !pasted.isEmpty, newSeed == nil {
      flash("That isn't a setup key or an otpauth:// link")
      return
    }
    do {
      let store = system.controller.store
      try store.replace(original, host: host, username: username, password: password, label: label)
      let normalized = SiteMatching.normalizedHost(host) ?? host
      if let newSeed {
        try store.saveOneTimeCode(newSeed, host: normalized, username: username)
        seed = newSeed
      } else if removingCode {
        try store.saveOneTimeCode(nil, host: normalized, username: username)
        seed = nil
      }
      codeInput = ""
      removingCode = false
      system.controller.storeDidChange()
      editing = false
      let saved = SavedCredential(host: normalized, username: username, label: label)
      // An edited login keeps Dew Agent's answer (`PasswordsSettings.loginChanged`).
      if let original { system.loginChanged(from: original, to: saved) }
      onSaved(saved)
    } catch {
      flash(String(describing: error))
    }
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
      try? system.controller.store.delete(host: original.host, username: original.username)
      system.loginChanged(from: original, to: nil)
      system.controller.storeDidChange()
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
      host = original.host
      username = original.username
      label = original.label
      password = (try? system.controller.store.password(host: original.host, username: original.username)) ?? ""
      codeInput = ""
      removingCode = false
      rebuild()
    }
  }

  private func toggleGenerator() {
    if let popover { popover.performClose(nil); return }
    let view = PasswordGeneratorView(app: app, accent: colors.accent) { [weak self] generated in
      guard let self else { return }
      if let generated {
        self.password = generated
        self.rebuild()
      }
      self.popover?.performClose(nil)
    }
    view.frame = CGRect(origin: .zero, size: view.fittingSize)
    // On the frame's frost (`DewPopoverFallbackFill`): the content has no fill of its own.
    let controller = DewPopoverFallbackFill.controller(view, app: app)
    let popover = DewPopover()
    popover.contentViewController = controller
    popover.contentSize = view.frame.size
    popover.behavior = .transient
    popover.animates = app.preferences.enableAnimations
    popover.delegate = self
    popover.appearance = NSAppearance(named: colors.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    self.popover = popover
    popover.show(relativeTo: generator.bounds, of: generator, preferredEdge: .maxX)
  }

  func popoverDidClose(_ notification: Notification) { popover = nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    divider.frame = CGRect(x: -5.5, y: 0, width: 1, height: bounds.height)
    divider.backgroundColor = SettingsHairline.color(in: appearance)
    let inner = bounds.insetBy(dx: 20, dy: 20)
    var y = inner.minY
    // The header: 32 pt high, 7 pt under it.
    let spec: IconSpec = URL(string: "https://\(host.isEmpty ? "example.com" : host)").map { .favicon(page: $0, fallback: "key.fill") } ?? .symbol("key.fill")
    if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 20, size: 30, height: 30), cache: imageCache, offline: false,
                                      appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: inner.minX, dy: y + 1)
    }
    heading.stringValue = host.isEmpty ? "New credential" : "\(SavedCredential(host: host, username: username).prettyHost) (\(label.isEmpty ? username : label))"
    heading.textColor = .labelColor
    let hs = heading.intrinsicContentSize
    heading.frame = CGRect(x: inner.minX + 30 + 10 - 2, y: y + (32 - hs.height) / 2, width: min(hs.width, inner.width - 40 + 4), height: hs.height)
    y += 32 + 7 + 10
    // The fields, 6 pt apart: the icon (20 pt, gray at 70 %), 8 pt, the field's chrome (8 × 6 pt in, r7).
    for f in fields {
      let th = max(16, ceil(f.text.intrinsicContentSize.height))
      let h = th + 12
      let sym = f.icon.name ?? ""
      if let g = SymbolImages.image(sym, pointSize: 13, color: NSColor.secondaryLabelColor.opacity(0.7), appearance: appearance, scale: scale) {
        g.apply(to: f.icon)
        f.icon.frame = CGRect(x: inner.minX + (20 - g.size.width) / 2, y: y + (h - g.size.height) / 2, width: g.size.width, height: g.size.height)
        iconHosts[f.key]?.frame = CGRect(x: inner.minX, y: y, width: 20, height: h)
      }
      var end = inner.maxX
      if f.key == "Password", editing {
        let gs = generator.fittingSize
        let box = CGSize(width: gs.width + 16, height: gs.height + 12)
        let rect = CGRect(x: end - box.width, y: y + (h - box.height) / 2, width: box.width, height: box.height)
        generatorFill.frame = rect
        generator.frame = rect
        end = rect.minX - 6
      }
      // The minus button, 6 pt after the code's field, in the generator's plate.
      if f.key == Self.codeKey, editing, savedCode {
        let ms = removeCode.fittingSize
        let box = CGSize(width: ms.width + 16, height: ms.height + 12)
        let rect = CGRect(x: end - box.width, y: y + (h - box.height) / 2, width: box.width, height: box.height)
        removeCodeFill.frame = rect
        removeCode.frame = rect
        end = rect.minX - 6
      }
      let chrome = CGRect(x: inner.minX + 20 + 8, y: y, width: max(0, end - inner.minX - 28), height: h)
      f.chrome.frame = chrome
      // The code field while editing has no copy button (what's typed there isn't saved yet).
      let hasValue = !value(f.key).isEmpty && !(f.key == Self.codeKey && editing)
      f.copy.isHidden = !hasValue
      var textEnd = chrome.maxX - 8
      if hasValue {
        let cs = f.copy.fittingSize
        f.copy.frame = CGRect(x: textEnd - cs.width, y: chrome.midY - cs.height / 2, width: cs.width, height: cs.height)
        textEnd = f.copy.frame.minX - 4
      }
      // The current code ("123 456") and, 4 pt before the copy button, the seconds it has left.
      if f.key == Self.codeKey, !editing, let seed {
        let now = Date()
        f.text.stringValue = OneTimeCodeSeed.spaced(seed.code(at: now))
        codeSeconds.stringValue = "\(seed.secondsLeft(at: now))s"
        codeSeconds.textColor = .secondaryLabelColor
        let ss = codeSeconds.intrinsicContentSize
        codeSeconds.frame = CGRect(x: textEnd - ss.width + 2, y: chrome.midY - ss.height / 2, width: ss.width, height: ss.height)
        textEnd = codeSeconds.frame.minX - 4 + 2
      }
      f.text.textColor = .labelColor
      f.text.frame = CGRect(x: chrome.minX + 8 - 2, y: chrome.midY - th / 2, width: max(0, textEnd - chrome.minX - 8 + 4), height: th)
      y += h + 6
    }
    y += 4
    // Dew Agent's row, 6 pt further down (`.padding(.top, 6)`), then the column's 10 pt.
    if let dewAgentRow {
      let ah = dewAgentRow.height(width: inner.width)
      dewAgentRow.frame = CGRect(x: inner.minX, y: y + 6, width: inner.width, height: ah)
      y += 6 + ah + 10
    }
    statusLabel.isHidden = status == nil
    statusLabel.stringValue = status ?? ""
    statusLabel.textColor = .mildDanger
    let ss = statusLabel.intrinsicContentSize
    statusLabel.frame = CGRect(x: inner.minX - 2, y: y, width: min(ss.width, inner.width + 4), height: ss.height)
    // The footer at the bottom: the warning (shown once Delete was pressed), 3 pt, the buttons at the end.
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
    // Delete sits at the start, the others at the end (a Spacer between).
    if editing, original != nil, let first = buttons.first {
      first.frame.origin.x = inner.minX
    }
    warning.textColor = NSColor.secondaryLabelColor.opacity(0.7)
    warning.alphaValue = deleteIntention ? 1 : 0
    let ws = warning.intrinsicContentSize
    warning.frame = CGRect(x: inner.minX - 2, y: inner.maxY - bh - 3 - ws.height, width: ws.width, height: ws.height)
  }
}

/// "Generate secure password" (`PasswordGeneratorView`, a 300 pt popover, 15 pt in): the length (8–28) on a slider, the
/// four kinds of character (the last one on can't be turned off), the password in monospace, Cancel / Save.
@MainActor
final class PasswordGeneratorView: NSView {
  private let app: AppState
  /// The accent as the card had it when it opened the popover (`layout()` reads no palette).
  private let accent: NSColor
  private var generator = PasswordGenerator()
  private var generated: String?
  private let done: (String?) -> Void
  private let title = Label(labelWithString: "Generate secure password")
  private let lengthLabel = Label(labelWithString: "")
  private let slider = NSSlider()
  private let minLabel = Label(labelWithString: "\(PasswordGenerator.lengthRange.lowerBound)")
  private let maxLabel = Label(labelWithString: "\(PasswordGenerator.lengthRange.upperBound)")
  private var toggles: [(NSTextField, NSSwitch, WritableKeyPath<PasswordGenerator, Bool>)] = []
  private let divider = StillLayer()
  private let output = Label(labelWithString: "")
  private let cancel = StandardButton()
  private let save = StandardButton()

  init(app: AppState, accent: NSColor, done: @escaping (String?) -> Void) {
    self.app = app
    self.accent = accent
    self.done = done
    super.init(frame: .zero)
    wantsLayer = true
    DewType.track(title, 17, weight: .semibold)
    addSubview(title)
    DewType.track(lengthLabel, 13, weight: .medium)
    addSubview(lengthLabel)
    slider.minValue = Double(PasswordGenerator.lengthRange.lowerBound)
    slider.maxValue = Double(PasswordGenerator.lengthRange.upperBound)
    slider.numberOfTickMarks = PasswordGenerator.lengthRange.count
    slider.allowsTickMarkValuesOnly = true
    slider.tickMarkPosition = .below
    slider.doubleValue = Double(generator.length)
    let sliderTarget = SettingsRowView.ActionTarget { [weak self] in
      guard let self else { return }
      self.generator.length = Int(self.slider.doubleValue)
      self.regenerate()
    }
    slider.target = sliderTarget
    slider.action = #selector(SettingsRowView.ActionTarget.run)
    objc_setAssociatedObject(slider, "dew.action", sliderTarget, .OBJC_ASSOCIATION_RETAIN)
    slider.trackFillColor = accent
    addSubview(slider)
    // The slider's end labels: the label font size, 10 pt ("28" 13 pt wide and "8" 7; the small system size, 11, drew
    // them a size bigger), in the slider's tint.
    for l in [minLabel, maxLabel] {
      DewType.track(l, NSFont.labelFontSize)
      l.textColor = accent
      addSubview(l)
    }
    for (name, key) in [("Uppercase", \PasswordGenerator.uppercase), ("Lowercase", \PasswordGenerator.lowercase),
                        ("Numbers", \PasswordGenerator.numbers), ("Special characters", \PasswordGenerator.special)] {
      let label = Label(labelWithString: name)
      label.font = Settings.titleFont
      addSubview(label)
      let toggle = NSSwitch()
      toggle.controlSize = .small
      Accent.apply(accent, to: toggle)  // `PrefToggleRow`'s `.tint(theme.accent)`
      toggle.state = generator[keyPath: key] ? .on : .off
      let target = SettingsRowView.ActionTarget { [weak self, weak toggle] in
        guard let self, let toggle else { return }
        let on = toggle.state == .on
        guard self.generator.allowsToggle(to: on) else { toggle.state = .on; return }
        self.generator[keyPath: key] = on
        self.regenerate()
      }
      toggle.target = target
      toggle.action = #selector(SettingsRowView.ActionTarget.run)
      objc_setAssociatedObject(toggle, "dew.action", target, .OBJC_ASSOCIATION_RETAIN)
      toggle.setAccessibilityLabel(name)
      addSubview(toggle)
      toggles.append((label, toggle, key))
    }
    layer?.addSublayer(divider)
    DewType.track(output, 13, design: .monospaced)
    output.isSelectable = true
    addSubview(output)
    for (b, t) in [(cancel, "Cancel"), (save, "Save")] {
      let l = Label(labelWithString: t)
      // `.simple`'s label: `StandardButtonStyle`'s `.headline.weight(.medium)` (13 pt medium).
      DewType.track(l, 13, weight: .medium)
      b.content.addSubview(l)
      b.setAccessibilityLabel(t)
      addSubview(b)
    }
    cancel.action = { [weak self] in
      self?.generated = nil
      self?.done(nil)
    }
    save.action = { [weak self] in
      guard let self, let generated = self.generated else { return }
      self.done(generated)
    }
    regenerate()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func regenerate() {
    generated = generator.generate()
    lengthLabel.stringValue = "Password length: \(generator.length)"
    output.stringValue = generated ?? ""
    needsLayout = true
  }

  override var fittingSize: NSSize {
    NSSize(width: 300, height: layoutAll(width: 300, apply: false))
  }

  override func layout() {
    super.layout()
    _ = layoutAll(width: bounds.width, apply: true)
  }

  /// Lays the column out (5 pt apart) and says its height.
  private func layoutAll(width: CGFloat, apply: Bool) -> CGFloat {
    let appearance = effectiveAppearance
    let inner = width - 30
    var y: CGFloat = 15
    let place = { (view: NSView, frame: CGRect) in if apply { view.frame = frame } }
    let ts = title.intrinsicContentSize
    place(title, CGRect(x: 15 - 2, y: y, width: ts.width, height: ts.height))
    y += ts.height + 10 + 5
    // The "Password length" line sits under the title's line height rounded up to the pixel (title 2 semibold:
    // 20.02 pt, 21 at 1x), where the label's own height is 20: by the label's height it drew 1 px higher than the
    // reference. The slider and the rows under it were already on their lines, so only this line moves.
    let scale = window?.backingScaleFactor ?? 2
    let titleLine = title.font.map { ceil(($0.ascender - $0.descender + $0.leading) * scale) / scale } ?? ts.height
    let ls = lengthLabel.intrinsicContentSize
    place(lengthLabel, CGRect(x: 15 - 2, y: y + max(0, titleLine - ts.height), width: ls.width, height: ls.height))
    y += ls.height + 5
    let mins = minLabel.intrinsicContentSize, maxs = maxLabel.intrinsicContentSize
    let sh = slider.intrinsicContentSize.height
    // The slider with its end labels, as drawn at 1x: the row 3 pt taller than AppKit's slider, the track 1 pt down in
    // it, 3 pt from each label's text (an NSSlider frame keeps 5 pt either side of its track), the labels' middles
    // 1.5 pt below the track's.
    let sy = y + 1
    place(minLabel, CGRect(x: 15 - 3, y: sy + (sh - mins.height) / 2 + 1.5, width: mins.width, height: mins.height))
    place(maxLabel, CGRect(x: 15 + inner - maxs.width + 2, y: sy + (sh - maxs.height) / 2 + 1.5, width: maxs.width, height: maxs.height))
    let sx = 15 + mins.width - 4 + 3
    place(slider, CGRect(x: sx, y: sy, width: max(0, 15 + inner - maxs.width + 4 - 3 - sx), height: sh))
    y += sh + 3 + 5 + 5
    for (label, toggle, _) in toggles {
      // The switch laid out by its track: a small NSSwitch's frame keeps 2 pt above and below its 20 pt track and 5 pt
      // right of it (its alignment rect says none), so rows are the track's height apart and the track ends at the
      // column's edge.
      let ss = toggle.intrinsicContentSize
      let room = (vertical: max(0, (ss.height - 20) / 2), right: CGFloat(5))
      let trackHeight = ss.height - 2 * room.vertical
      let lh = label.intrinsicContentSize
      let rowHeight = max(trackHeight, lh.height)
      place(toggle, CGRect(x: 15 + inner - ss.width + room.right, y: y + (rowHeight - trackHeight) / 2 - room.vertical,
                           width: ss.width, height: ss.height))
      place(label, CGRect(x: 15 - 2, y: y + (rowHeight - lh.height) / 2, width: lh.width, height: lh.height))
      if apply { label.textColor = .labelColor }
      y += rowHeight + 5
    }
    y += 8
    if apply {
      divider.frame = CGRect(x: 15, y: y, width: inner, height: 1)
      divider.backgroundColor = NSColor.separatorColor.opacity(0.5).cgColor(in: appearance)
    }
    y += 1 + 5
    let os = output.intrinsicContentSize
    if apply { output.textColor = .labelColor }
    place(output, CGRect(x: 15 - 2, y: y, width: min(os.width, inner + 4), height: os.height))
    y += os.height + 5
    var bx = 15 + inner
    var bh: CGFloat = 0
    for (b, color) in [(save, accent), (cancel, NSColor.secondaryLabelColor)] {
      guard let l = b.content.subviews.first as? NSTextField else { continue }
      let s = l.intrinsicContentSize
      let size = CGSize(width: s.width - 4 + 20, height: s.height + 16)
      bh = size.height
      place(b, CGRect(x: bx - size.width, y: y, width: size.width, height: size.height))
      if apply {
        l.frame = CGRect(x: 8, y: 8, width: s.width, height: s.height)
        l.textColor = .labelColor
        b.color = color.opacity(0.3)
        b.hoveredColor = color.opacity(0.2)
      }
      bx -= size.width + 5
    }
    if apply {
      save.alphaValue = generated == nil ? 0.5 : 1
      save.isEnabled = generated != nil
    }
    y += bh + 15
    return y
  }
}

/// A view whose frames run top-down.
class PasswordsFlipped: NSView {
  override var isFlipped: Bool { true }
}

/// The fill behind a list's header ("Saved credentials", "Saved addresses", "Saved cards"): it spans the list and sits
/// above it, so it takes no clicks, and a press on a row reaches the row.
final class PasswordsHeaderBack: PasswordsFlipped {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
