import AppKit
import DewCore

/// Settings › Websites (`WebsitePreferencesView`, in AppKit): what applies everywhere (fitting pages a little too wide,
/// the ad blocker, notifications, third-party cookies), then each website's own settings beside the list of sites, and "Website data ›".
@MainActor
enum WebsitePreferences {
  /// The workspace-notification choices as Settings words (`WebsitePreferencesView.workspacesTitle`).
  static func workspacesTitle(_ setting: WebNotificationSetting) -> String {
    switch setting {
    case .all: return "Every workspace"
    case .currentWorkspace: return "The one you're in"
    case .none: return "None"
    }
  }

  static func page(env: CommandEnvironment, app: AppState, navigate: @escaping (PreferencesCategory) -> Void) -> NSView {
    let ctx = env.context
    let provider = env.extensions as? any ExtensionDefaultsProviding
    let sites = app.commandSystem?.sitePreferences
    // The list keeps its selection while the page is built again.
    let list = sites.map { SitePreferencesList(sites: $0, env: env, app: app, initialSelection: .defaultRow, showsTitle: false) }
    return SettingsPage(app: app, id: "websites") {
      // Trust and privacy across every site (fitting pages that are slightly too wide moved to Pages & Links › Pages).
      var across: [Settings.Row] = []
      // The pick at once, "Installing <name>…" while it installs, or what didn't install with Try again
      // (`SettingsDefaultPicker`); the page's observation follows it.
      if let provider { across.append(Settings.defaultPicker(.adBlocker, provider: provider)) }
      let settings = WebNotificationSetting.allCases
      across.append(Settings.Row(title: "Notifications from workspaces",
                                     subtitle: "Each website still asks first.",
                                     control: .picker(id: nil, titles: settings.map(Self.workspacesTitle),
                                                      selected: { settings.firstIndex(of: ctx.notificationSetting) ?? 0 },
                                                      pick: { ctx.notificationSetting = settings[$0] })))
      across.append(Settings.Row(title: "Third-party cookies", subtitle: "Some sites need them, like Microsoft Teams.",
                                     control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.allowThirdPartyCookies) },
                                                      set: { value in
                                                        // Applies at once (Chrome's cookie_controls_mode is live): no restart to ask for.
                                                        ctx.setBoolPreference(.allowThirdPartyCookies, value)
                                                      })))
      // FedCM's own prompts (One Tap): only on an engine with FedCM (patch 0055). Applies at once.
      if ctx.showsSignInPrompts {
        across.append(Settings.Row(title: "Sign-in prompts", subtitle: "Sites can offer to sign you in with Google.",
                                       control: .toggle(id: nil, disabled: false, disabledValue: false,
                                                        get: { ctx.boolPreference(.allowSignInPrompts) },
                                                        set: { ctx.setBoolPreference(.allowSignInPrompts, $0) })))
      }
      var each: [Settings.Row] = []
      if let list {
        // The sites and each one's settings in a sheet over Settings, as every sub-view (it was a 300 pt split view
        // inside the card).
        each.append(Settings.Row(title: "Site settings", subtitle: "Zoom, permissions and more.",
                                     control: .link(value: nil, id: "websites.sites") {
                                       var sheet = SettingsSheet(id: "siteSettings", kind: .panel(title: "Site settings", content: list, footer: nil))
                                       sheet.subtitle = "Default applies to every site you haven't changed."
                                       PreferencesView.sheets(for: env)?.present(sheet: sheet)
                                     }))
      } else {
        each.append(Settings.Row(title: "Website settings aren't in this build."))
      }
      each.append(Settings.Row(title: "Website data", subtitle: "Cookies and storage kept on this Mac.",
                                   control: .link(value: nil, id: "websites.data") { navigate(.websiteSettings(.manageWebsiteData)) }))
      return [
        Settings.Group(title: "Across all websites", footer: nil, rows: across),
        Settings.Group(title: "Each website", footer: nil, rows: each),
      ]
    }
  }
}

/// "All websites" beside the chosen site's settings (`SitePreferencesListView`): the sites on a flat card 170 pt wide, r14,
/// its rows 4 pt in; Settings puts "Default" first with a hairline under it, the Website
/// settings modal its big title over the list and "Default" at the bottom. The chosen site whose row goes away (Reset,
/// or an edit that matches the default again) stays listed where it was while it's chosen.
@MainActor
final class SitePreferencesList: NSView, SettingsSheetSideColumn {
  /// `site`: that site chosen, and listed where it would be, or first while it has no settings of its own yet.
  enum InitialSelection: Equatable { case firstSite, defaultRow, site(String) }

  /// In Settings' sheet (no title of its own): the sites' card runs down the sheet's left from its top, as Settings' page
  /// list, and the sheet's title sits over the site's settings beside it (`SettingsSheetSideColumn`).
  var sideColumnWidth: CGFloat { showsTitle ? 0 : 162 + Self.columnInset * 2 + 8 }
  var headerHeight: CGFloat = 0 { didSet { if headerHeight != oldValue { needsLayout = true } } }

  /// A site's row (`SitePreferenceRow`): its name's line (the title font's, as tall as a label in it: 16 pt for 13 pt)
  /// or the 15 pt icon, 10 pt in above and below, 2 pt out. With 15 for the line, every row was 1 pt short of the
  /// reference.
  /// The column card's corner and its rows' inset: r14 around the rows' r10, 4 pt in (concentric, design rule R3).
  static let columnRadius: CGFloat = 14
  static let columnInset: CGFloat = 4

  /// Measured once per Text size.
  static var rowHeight: CGFloat {
    if let kept = rowHeightKept, kept.scale == DewType.scale { return kept.height }
    let probe = Label(labelWithString: "Default")
    probe.font = Settings.titleFont
    let height = max(15, ceil(probe.intrinsicContentSize.height)) + 20 + 4
    rowHeightKept = (DewType.scale, height)
    return height
  }
  private static var rowHeightKept: (scale: CGFloat, height: CGFloat)?

  private let sites: SitePreferencesHost
  private let env: CommandEnvironment
  private let app: AppState
  private let showsTitle: Bool
  /// Flipped: its title, rows and hairline are laid out from the top (a plain NSView put the title at the bottom and
  /// "Default" at the top in the Website settings modal).
  private let side = SettingsPage.Flipped()
  private let title = Label(labelWithString: "All websites")
  private let divider = StillLayer()
  private let listScroll = NSScrollView()
  private let listColumn = SettingsPage.Flipped()
  private var defaultRow: SitePreferenceRow?
  private var rows: [SitePreferenceRow] = []
  /// The column's background color, read while in a window (layout reads only this).
  private let colorFeed = PaletteFeed()
  private let editorScroll = NSScrollView()
  /// The scroll view's document: the editor 4 pt down in it (it was at the top, 4 px high, in the Website settings
  /// modal and Settings › Websites alike).
  private let editorHost = SettingsPage.Flipped()
  private var editorView: (NSView & SiteSettingsEditorView)?
  /// Selected host ("" = Default).
  private var selected: String?
  private var kept: (host: String, index: Int)?
  private var lastHosts: [String] = []
  private var observing: SitePreferenceStore?
  private var lastEditorWidth: CGFloat = 0
  var showsTitleForFitting: Bool { showsTitle }
  var titleHeightForFitting: CGFloat { title.intrinsicContentSize.height }
  var rowCountForFitting: Int { rows.count }
  func editorHeightForFitting(width: CGFloat) -> CGFloat? { editorView?.height(width: width) }

  init(sites: SitePreferencesHost, env: CommandEnvironment, app: AppState, initialSelection: InitialSelection, showsTitle: Bool) {
    self.sites = sites
    self.env = env
    self.app = app
    self.showsTitle = showsTitle
    super.init(frame: .zero)
    wantsLayer = true
    side.wantsLayer = true
    side.layer?.cornerRadius = Self.columnRadius
    side.layer?.cornerCurve = .continuous
    side.layer?.borderWidth = 1
    // The keys' shadow and side reach past a row, not past the card: the card clips at its own corners only.
    side.layer?.masksToBounds = false
    addSubview(side)
    DewType.track(title, 17, weight: .semibold)
    title.isHidden = !showsTitle
    side.addSubview(title)
    side.layer?.addSublayer(divider)
    listScroll.drawsBackground = false
    listScroll.hasVerticalScroller = false
    listScroll.documentView = listColumn
    side.addSubview(listScroll)
    // A row scrolled under or out from under a still pointer gets no entry or exit from AppKit: a scroll sets the hover.
    _ = hover
    editorScroll.drawsBackground = false
    editorScroll.hasVerticalScroller = false
    editorScroll.documentView = editorHost
    addSubview(editorScroll)
    let hosts = self.hosts
    lastHosts = hosts
    switch initialSelection {
    case .defaultRow: selected = ""
    case .firstSite: selected = hosts.first ?? ""
    case .site(let host):
      selected = host
      if !hosts.contains(host) { kept = (host, 0) }
    }
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The listed site row under the pointer, by host (`ScrollHover`): AppKit sends no entry or exit to a row that moved
  /// under or out from under a still pointer (rows stayed lit, or the one under it stayed unlit), so a scroll, a row's
  /// entry or exit (`left(at:)`: none lights there) and a move in the list (`pointerTracking`) read it from the pointer.
  /// The default row sits above the list, out of its scroll, and keeps its own.
  private lazy var hover: ScrollHover<String> = ScrollHover(listScroll, row: { [weak self] sample in
    sample.row(in: self?.rows ?? [])?.host
  }, changed: { [weak self] old, new in
    for row in self?.rows ?? [] where row.host == old || row.host == new { row.setHover(row.host == new) }
  })

  private var pointerTracking: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let pointerTracking { removeTrackingArea(pointerTracking) }
    // Pointer action: none — the rows' hover look follows the pointer
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    pointerTracking = area
  }

  // Pointer action: none — the rows' hover look
  override func mouseMoved(with event: NSEvent) { hover.sync(at: event.locationInWindow) }
  // Pointer action: none — the rows' hover look
  override func mouseExited(with event: NSEvent) { hover.clear() }

  /// The sites, then the installed extensions with a kept camera or microphone answer, by name (each by its origin,
  /// `ExtensionMediaEditor.listKey`, which no host matches).
  private var hosts: [String] {
    let extensions = ExtensionMediaEditor.listed(app.extensions?.model.installed ?? [], store: sites.store, engine: sites.engine)
    return sites.listedHosts(thirdPartyCookiesBlockedEverywhere: !env.context.boolPreference(.allowThirdPartyCookies))
      + extensions.map { ExtensionMediaEditor.listKey($0.id) }
  }

  /// `hosts`, with the chosen site kept in its place once its row went away (`SitePreferencesListView.listedHosts`).
  private var listedHosts: [String] {
    guard let kept, kept.host == selected else { return hosts }
    var listed = hosts.filter { $0 != kept.host }
    listed.insert(kept.host, at: min(kept.index, listed.count))
    return listed
  }

  private func select(_ host: String) {
    if kept?.host != host { kept = nil }
    selected = host
    rebuild()
  }

  /// An edit: the chosen site's row going away keeps it listed where it was.
  private func edited() {
    let new = hosts
    if let selected, !selected.isEmpty, !new.contains(selected), kept?.host != selected, let index = lastHosts.firstIndex(of: selected) {
      kept = (selected, index)
    }
    lastHosts = new
    rebuildList()
  }

  private func rebuild() {
    rebuildList()
    editorView?.removeFromSuperview()
    editorView = nil
    if let selected, let id = ExtensionMediaEditor.extensionID(ofListKey: selected) {
      // An extension: its camera and microphone, nothing else of a site's.
      if let engine = sites.engine {
        let store = SitePreferenceStoreObserver(sites.store) { [weak self] in self?.edited() }
        let editor = ExtensionMediaEditor(extensionID: id, name: SitePreferenceRow.extensionName(id, app: app), store: store, engine: engine,
                                          isInstalled: { [weak app] in app?.extensions?.model.info(id) != nil })
        let view = ExtensionMediaPreferencesView(editor: editor, app: app) { [weak self] in self?.edited() }
        editorHost.addSubview(view)
        editorView = view
      }
    } else if let selected {
      let store = SitePreferenceStoreObserver(sites.store) { [weak self] in self?.edited() }
      let editor = SitePreferenceEditor(host: selected.isEmpty ? nil : selected, store: store, engine: sites.engine)
      let view = SitePreferencesView(editor: editor, env: env, app: app)
      editorHost.addSubview(view)
      editorView = view
    }
    needsLayout = true
  }

  private func rebuildList() {
    defaultRow?.removeFromSuperview()
    for r in rows { r.removeFromSuperview() }
    let app = self.app
    let make = { [weak self] (host: String) -> SitePreferenceRow in
      let row = SitePreferenceRow(app: app, host: host, selected: self?.selected == host) { self?.select(host) }
      row.pointerCrossed = { point, entered in entered ? self?.hover.sync(at: point) : self?.hover.left(at: point) }
      // A listed row made again keeps the hover it had.
      if self?.hover.current == host { row.setHover(true) }
      return row
    }
    let d = make("")
    // Out of the list's scroll: its own entry and exit set its hover.
    d.ownsHover = true
    defaultRow = d
    side.addSubview(d)
    rows = listedHosts.map(make)
    for r in rows { listColumn.addSubview(r) }
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    colorFeed.follow(self, app: app)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    // The column: a flat Settings card (the primary at 4.5 %, its 8 % edge), r14: its rows (r10) 4 pt in on every side,
    // so their corners are concentric with its (design rule R3); 8 pt to the settings.
    let pad = Self.columnInset
    let sideWidth: CGFloat = 162 + pad * 2
    side.frame = CGRect(x: 0, y: 0, width: sideWidth, height: bounds.height)
    side.layer?.backgroundColor = NSColor.labelColor.opacity(0.045).cgColor(in: appearance)
    side.layer?.borderColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
    var y: CGFloat = pad
    let rowHeight = Self.rowHeight
    let rowWidth = sideWidth - pad * 2
    if showsTitle {
      let ts = title.intrinsicContentSize
      title.frame = CGRect(x: pad + 10 - 2, y: y + 10, width: ts.width, height: ts.height)
      y += ts.height + 20 + 4
    } else if let d = defaultRow {
      d.frame = CGRect(x: pad, y: y, width: rowWidth, height: rowHeight)
      y += rowHeight + 4
      divider.frame = CGRect(x: pad + 10, y: y, width: rowWidth - 20, height: 1)
      divider.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
      y += 1 + 4
    }
    var bottom = bounds.height - pad
    if showsTitle, let d = defaultRow {
      bottom -= rowHeight + 4
      d.frame = CGRect(x: pad, y: bottom + 4, width: rowWidth, height: rowHeight)
      divider.frame = CGRect(x: pad + 10, y: bottom - 1, width: rowWidth - 20, height: 1)
      divider.backgroundColor = NSColor.labelColor.opacity(0.07).cgColor(in: appearance)
    }
    let listHeight = min(450, max(0, bottom - y))
    listScroll.frame = CGRect(x: pad, y: y, width: rowWidth, height: listHeight)
    var ry: CGFloat = 0
    for r in rows {
      r.frame = CGRect(x: 0, y: ry, width: rowWidth, height: rowHeight)
      ry += rowHeight
    }
    listColumn.frame = CGRect(x: 0, y: 0, width: rowWidth, height: max(listHeight, ry))
    let ex = sideWidth + 8
    // Under the sheet's header when the card runs from the sheet's top (`headerHeight`), else from the top.
    let top = headerHeight
    editorScroll.frame = CGRect(x: ex, y: top, width: max(0, bounds.width - ex), height: max(0, bounds.height - top))
    lastEditorWidth = editorScroll.frame.width
    if let editorView {
      let room = editorScroll.frame.height
      let h = editorView.height(width: editorScroll.frame.width)
      editorHost.frame = CGRect(x: 0, y: 0, width: editorScroll.frame.width, height: max(h + 8, room))
      editorView.frame = CGRect(x: 0, y: top > 0 ? 0 : 4, width: editorScroll.frame.width, height: max(h, room - 8))
    }
  }
}

extension SitePreferencesList {
  /// Its height at its ideal size (`.fixedSize(horizontal: false, vertical: true)`, the Website settings modal): the
  /// column (its title, the sites up to 450 pt, Default under a hairline) beside the chosen site's settings, the taller.
  func fittingHeight(width: CGFloat) -> CGFloat {
    let rowHeight = Self.rowHeight
    let pad = Self.columnInset
    var column: CGFloat = pad
    if showsTitleForFitting {
      column += ceil(titleHeightForFitting) + 20 + 4
    } else {
      column += rowHeight + 4 + 1 + 4
    }
    column += min(450, CGFloat(rowCountForFitting) * rowHeight)
    if showsTitleForFitting { column += 1 + 4 + rowHeight }
    column += pad
    let editor = (editorHeightForFitting(width: max(0, width - (162 + pad * 2 + 8))) ?? 0) + 8
    return max(column, editor)
  }
}

/// The `.preferencesList` modal (`SitePreferencesModalView`, "Website settings"): the list at its ideal height, 548 pt wide,
/// on the panel color (solid), r18, with the panel outline.
@MainActor
final class PreferencesListModal: NSView {
  static let cornerRadius: CGFloat = 18
  private let app: AppState
  private let list: SitePreferencesList
  private let outline = StillShapeLayer()
  private let colorFeed = PaletteFeed()

  /// `host`: that site chosen (a page's "Settings for" its site); else the first site.
  init(sites: SitePreferencesHost, env: CommandEnvironment, app: AppState, host: String? = nil) {
    self.app = app
    list = SitePreferencesList(sites: sites, env: env, app: app, initialSelection: host.map { .site($0) } ?? .firstSite, showsTitle: true)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = Self.cornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    addSubview(list)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    setAccessibilityIdentifier("modal.preferencesList")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize { NSSize(width: 548, height: ceil(list.fittingHeight(width: 548))) }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    colorFeed.follow(self, app: app)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    layer?.backgroundColor = colorFeed.colors.background.cgColor(in: appearance)
    list.frame = bounds
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: Self.cornerRadius - 0.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
  }
}

/// A site in the list (`SitePreferenceRow`): its icon (15 pt; a globe for Default) 10 pt before its name ("www."
/// dropped; primary when chosen, else gray), 10 pt in, on the page rows' key (`SettingsRowKey`: chosen, the accent's
/// tint raised; hovered, lifted in two thirds of it; r10), 2 pt above and below.
@MainActor
final class SitePreferenceRow: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  // No first mouse: the click that makes the window key doesn't select it (the first-click spec's tap areas). Its words
  // are its own: a label says yes to that click and hands it on.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  private let app: AppState
  let host: String
  private let selected: Bool
  private let select: () -> Void
  private let key = SettingsRowKey()
  private let icon = StillLayer()
  private let label = Label(labelWithString: "")
  private(set) var hovering = false
  private var pressed = false
  private var tracking: NSTrackingArea?
  private let colorFeed = PaletteFeed()
  /// `.dewToolTipReveal(name, side: .trailing)`: the whole name while it's cut off; made on the first hover.
  private var nameTip: ToolTip?
  /// An extension's row (`ExtensionMediaEditor.listKey`): its own icon, where a site's favicon goes.
  private var extensionIcon: ExtensionIcon?

  /// An extension by its name, never its id.
  static func extensionName(_ id: String, app: AppState) -> String { app.extensions?.model.info(id)?.name ?? "An extension" }

  init(app: AppState, host: String, selected: Bool, select: @escaping () -> Void) {
    self.app = app
    self.host = host
    self.selected = selected
    self.select = select
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    addSubview(key)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    label.font = Settings.titleFont
    label.lineBreakMode = .byTruncatingTail
    if let id = ExtensionMediaEditor.extensionID(ofListKey: host) {
      label.stringValue = Self.extensionName(id, app: app)
      if let system = app.extensions {
        let icon = ExtensionIcon(system: system, id: id, size: 15)
        addSubview(icon)
        extensionIcon = icon
      }
      ViewAnchors.tag(self, "sitePreferences.extension.\(id)")
    } else {
      label.stringValue = host.isEmpty ? "Default" : PagePreference.normalizedHost(host) ?? host
    }
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(label.stringValue)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let box = bounds.insetBy(dx: 0, dy: 2)
    key.frame = box
    key.accent = colorFeed.colors.accent
    key.state = selected ? .chosen : hovering ? .hovered : .rest
    key.pressed = pressed
    let spec: IconSpec = !host.isEmpty ? URL(string: "https://\(host)").map { .favicon(page: $0, fallback: "globe") } ?? .symbol("globe") : .symbol("globe")
    if let extensionIcon {
      extensionIcon.frame = CGRect(x: 10, y: box.minY + (box.height - 15) / 2, width: 15, height: 15)
    } else if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 13, size: 15, height: 15), cache: app.commandSystem?.imageCache, offline: false,
                                      appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.contentsScale = scale
      icon.frame = drawn.frame.offsetBy(dx: 10, dy: box.minY + (box.height - 15) / 2)
    }
    label.textColor = selected ? .labelColor : .secondaryLabelColor
    let ls = label.intrinsicContentSize
    let x: CGFloat = 10 + 15 + 10
    label.frame = CGRect(x: x - 2, y: box.minY + (box.height - ls.height) / 2, width: min(ls.width, bounds.width - x - 10 + 4), height: ls.height)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// The list sets it as the pointer is (`syncHover(at:)`: a scroll, a row's entry, a move in the list), lets it go when
  /// the pointer leaves away from it (`hoverLeft(at:)`) or leaves the list (all off).
  func setHover(_ on: Bool) {
    guard hovering != on else { return }
    hovering = on
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    colorFeed.follow(self, app: app)
  }

  /// The pointer came onto or left this row, at that point in the window: the list sets every row's hover from it.
  var pointerCrossed: ((_ point: NSPoint, _ entered: Bool) -> Void)?
  /// Its entry and exit set its own hover: the default row, out of the list's scroll. A listed row's is the list's.
  var ownsHover = false

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) {
    if ownsHover { setHover(true) }
    pointerCrossed?(event.locationInWindow, true)
    guard nameTip == nil else { return }
    nameTip = ToolTip.reveal(on: label, app: app, text: { [weak self] in self?.label.stringValue ?? "" },
                                 font: { [weak self] in self?.label.font }, side: .trailing)
    // Made on this hover: when the pointer came in over the name, the tip hears this entry too (its own tracking
    // started with the pointer already inside).
    if label.bounds.contains(label.convert(event.locationInWindow, from: nil)) { nameTip?.mouseEntered(with: event) }
  }

  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) {
    if ownsHover { setHover(false) }
    pointerCrossed?(event.locationInWindow, false)
  }
  // Pointer action: none — a button (pressed, its key goes flat)
  override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    pressed = false
    needsLayout = true
    if bounds.contains(convert(event.locationInWindow, from: nil)) { select() }
  }
}

/// Forwards to a store and reports edits (`SitePreferenceStoreObserver`): the list refreshes when rows come and go.
@MainActor
final class SitePreferenceStoreObserver: SitePreferenceStore {
  let base: any SitePreferenceStore
  let changed: () -> Void
  init(_ base: any SitePreferenceStore, changed: @escaping () -> Void) { self.base = base; self.changed = changed }
  var defaultPreference: PagePreference { base.defaultPreference }
  var sitePreferences: [PagePreference] { base.sitePreferences }
  func add(_ preference: PagePreference) { base.add(preference) }
  func remove(_ preference: PagePreference) { base.remove(preference) }
  func row(forEditing current: PagePreference, host: String) -> PagePreference { base.row(forEditing: current, host: host) }
  func didChange(_ preference: PagePreference?) {
    base.didChange(preference)
    changed()
  }
  /// With what the edit wrote (the camera / microphone chosen), as the store's own edits report it.
  func didChange(_ preference: PagePreference?, contentSettings: [ContentSettingWrite]) {
    base.didChange(preference, contentSettings: contentSettings)
    changed()
  }
}

/// A site's settings (`SitePreferencesView`, as Settings shows it): its icon and "Settings for …" (13 pt semibold) with
/// Reset; Preferences (the ad blocker's popup, Zoom), Permissions, Compatibility ("User agent"), each under an 11 pt semibold
/// title at 40 %; rows at least 26 pt, 10 pt apart; 14 pt in, 12 above and below. In the site menu (`tabID`) the site's
/// page tweaks follow, each with its switch, and "Hide something"; with `showsWebsiteData`, Website data's clear for the
/// page's site (asking first when it's broader than the page's host).
@MainActor
final class SitePreferencesView: NSView {
  private let editor: SitePreferenceEditor
  private let env: CommandEnvironment
  private let app: AppState
  private let showsWebsiteData: Bool
  private let tabID: UUID?
  /// `@Environment(\.dismiss)`: the site menu's popover closes ("Hide something").
  var dismiss: (() -> Void)?
  /// The suggestion's card went (Not now, Never), or Website data's controls changed (its confirmation, what went
  /// wrong): its host takes the new `height(width:)` (the title's popover follows, sizing to its content).
  var heightChanged: (() -> Void)?
  /// Website data's `@State`s: asking first (a site broader than the page's host), clearing, cleared, what went wrong.
  private var confirmingWebsiteDataClear = false
  private var clearingWebsiteData = false
  private var clearedWebsiteData = false
  private var websiteDataClearProblem: String?
  /// Where Website data's controls start in `items` (after its title; they come last) and what they clear: a change of
  /// their state builds them again.
  private var websiteData: (start: Int, site: String, profileID: UUID?)?
  private var shownTweaks: [UUID] = []
  /// The storage-access grants shown under "Third-party cookies" (a grant gone or added builds the rows again).
  private var shownGrants: [String] = []
  private let favicon = StillLayer()
  private let title = Label(labelWithString: "")
  private let reset = StandardButton()
  private let resetLabel = Label(labelWithString: "Reset")
  private var items: [Item] = []
  private var observation: StateObservation?
  /// Dew's suggestion for this site, on top (not on a private page): made once, as the menu opens.
  private var suggestionCard: SiteSuggestionCard?

  private enum Item {
    case section(NSTextField)
    case row(NSTextField, NSView, CGFloat)
    /// A page tweak: its emoji in 16 pt, its name (13 pt, one line) over "Stopped working" (11 pt, secondary) 1 pt apart,
    /// its switch at the end; 8 pt apart.
    case tweak(emoji: NSTextField, name: NSTextField, note: NSTextField?, toggle: NSSwitch, id: UUID)
    /// A line of words across the row ("Tweaks are off in incognito").
    case text(NSTextField)
    /// Words at the start (or none) and a button at the end ("Hide something", Website data's action).
    case trailing(NSTextField?, StandardButton, NSTextField)
    /// Words wrapping across the row (Website data's confirmation and what went wrong: 11 pt, secondary).
    case wrapped(NSTextField)
    /// Buttons at the end, 8 pt apart (Website data's Cancel and Clear data).
    case buttons([(StandardButton, NSTextField)])
    /// A gray 11 pt line that wraps, with a button at the end (a login pop-up's grant and its Remove).
    case note(NSTextField, StandardButton, NSTextField)
  }

  init(editor: SitePreferenceEditor, env: CommandEnvironment, app: AppState, showsWebsiteData: Bool = false, tabID: UUID? = nil) {
    self.editor = editor
    self.env = env
    self.app = app
    self.showsWebsiteData = showsWebsiteData
    self.tabID = tabID
    super.init(frame: .zero)
    wantsLayer = true
    favicon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(favicon)
    DewType.track(title, 13, weight: .semibold)
    addSubview(title)
    DewType.track(resetLabel, 12)
    reset.content.addSubview(resetLabel)
    reset.action = { [weak self] in
      guard let self, self.editor.canReset else { return }
      self.editor.reset()
    }
    reset.setAccessibilityLabel("Reset")
    addSubview(reset)
    if !editor.isPrivate, let host = editor.host, let suggestions = env.suggestions,
       let card = SiteSuggestionCard(suggestions: suggestions, site: SiteMatching.site(of: host), app: app, close: { [weak self] in self?.dismiss?() }) {
      card.onGone = { [weak self] in
        self?.needsLayout = true
        self?.superview?.needsLayout = true
        self?.heightChanged?()
      }
      addSubview(card)
      suggestionCard = card
    }
    observation = StateObservation(read: { [weak self] in
      guard let self else { return }
      _ = self.editor.revision
      _ = self.editor.preference
      if let library = self.tweakLibrary, let host = self.editor.host {
        let tweaks = library.pageTweaks(forHost: host)
        _ = library.tweaksAllOff
        for tweak in tweaks { _ = library.tweakShowsOn(tweak) }
      }
    }, changed: { [weak self] _ in self?.changed() })
    build()
    canReset = editor.canReset
  }

  /// Whether Reset can reset, as last read (the editor is `@Observable`: layout reads this).
  private var canReset = false

  /// The site menu's tweak library (only with a page to point at).
  private var tweakLibrary: BrowserLibrary? { tabID == nil ? nil : env.context.tweakLibrary }

  /// A new or gone tweak builds the rows again; anything else refreshes the values.
  private func changed() {
    canReset = editor.canReset
    needsLayout = true
    let ids = tweakLibrary.flatMap { library in editor.host.map { library.pageTweaks(forHost: $0).map(\.id) } } ?? []
    let grants = showsThirdPartyCookies ? editor.storageAccessGrants.map(\.site) : []
    guard (ids != shownTweaks && !editor.isPrivate) || grants != shownGrants else { refresh(); return }
    defer { heightChanged?() }
    for item in items { remove(item) }
    items = []
    build()
    superview?.needsLayout = true
  }

  /// An item's views out of the view.
  private func remove(_ item: Item) {
    switch item {
    case let .section(l): l.removeFromSuperview()
    case let .row(l, c, _): l.removeFromSuperview(); c.removeFromSuperview()
    case let .tweak(e, n, note, t, _): e.removeFromSuperview(); n.removeFromSuperview(); note?.removeFromSuperview(); t.removeFromSuperview()
    case let .text(l): l.removeFromSuperview()
    case let .trailing(l, b, _): l?.removeFromSuperview(); b.removeFromSuperview()
    case let .wrapped(l): l.removeFromSuperview()
    case let .buttons(pairs): for (b, _) in pairs { b.removeFromSuperview() }
    case let .note(l, b, _): l.removeFromSuperview(); b.removeFromSuperview()
    }
  }

  /// `SitePreferencesView.profileID(of:)`: the profile Website data's Clear clears (`.some(nil)`: Personal's).
  static func profileID(of profile: ProfileKind) -> UUID?? {
    switch profile {
    case .shared: return .some(nil)
    case .isolated(let id): return UUID(uuidString: id).map { .some($0) }
    case .incognito: return nil
    }
  }

  private func textLabel(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor) -> Label {
    let label = Label(labelWithString: text)
    DewType.track(label, size)
    label.textColor = color
    label.lineBreakMode = .byTruncatingTail
    addSubview(label)
    return label
  }

  /// `.simple(color, slim: true)` with a callout label 3 pt further in either side (`font`: another label's, without them,
  /// as Cancel and Clear data's: the style's headline medium).
  private func slimButton(_ text: String, color: NSColor, id: String?, font: NSFont? = nil,
                          action: @escaping () -> Void) -> (StandardButton, NSTextField) {
    let button = StandardButton()
    let label = Label(labelWithString: text)
    if let font { label.font = font } else { DewType.track(label, 12) }
    label.textColor = .labelColor
    button.content.addSubview(label)
    button.color = color.opacity(0.3)
    button.hoveredColor = color.opacity(0.2)
    button.action = action
    button.setAccessibilityLabel(text)
    if let id {
      button.setAccessibilityIdentifier(id)
      ViewAnchors.tag(button, id)
    }
    addSubview(button)
    return (button, label)
  }

  /// The site's page tweaks (`tweaksSection`): none on a private page.
  private func buildTweaks(library: BrowserLibrary, host: String, tabID: UUID) {
    if editor.isPrivate {
      section("Tweaks")
      let label = textLabel("Tweaks are off in incognito", color: .secondaryLabelColor)
      AccessibilityFixes.setIdentifier("sitePreferences.tweaks.incognito", on: label)
      ViewAnchors.tag(label, "sitePreferences.tweaks.incognito")
      items.append(.text(label))
      shownTweaks = []
      return
    }
    let tweaks = library.pageTweaks(forHost: host)
    shownTweaks = tweaks.map(\.id)
    let site = TweakCheck.site(host) ?? host
    section(tweaks.isEmpty ? "Tweaks" : "\(tweaks.count) \("tweak".pluralize(count: tweaks.count)) on \(site)")
    for tweak in tweaks {
      let emoji = textLabel(tweak.recipe.emoji)
      emoji.alignment = .center
      let name = textLabel(tweak.recipe.name)
      var note: NSTextField?
      if let text = TweaksSettingsText.troubleNote(library, tweak) {
        let label = textLabel(text, size: 11, color: .secondaryLabelColor)
        AccessibilityFixes.setIdentifier("sitePreferences.tweak.stopped.\(tweak.id.uuidString)", on: label)
        note = label
      }
      let toggle = NSSwitch()
      toggle.controlSize = .small
      Accent.apply(app.palette.accent, to: toggle)  // `.tint(theme.accent)`
      toggle.state = library.tweakShowsOn(tweak) ? .on : .off
      toggle.isEnabled = !library.tweaksAllOff
      let id = tweak.id
      let target = SettingsRowView.ActionTarget { [weak toggle, weak library] in library?.setTweak(id, on: toggle?.state == .on) }
      toggle.target = target
      toggle.action = #selector(SettingsRowView.ActionTarget.run)
      objc_setAssociatedObject(toggle, "dew.action", target, .OBJC_ASSOCIATION_RETAIN)
      toggle.setAccessibilityLabel(tweak.recipe.name)
      AccessibilityFixes.setIdentifier("sitePreferences.tweak.\(id.uuidString)", on: toggle)
      ViewAnchors.tag(toggle, "sitePreferences.tweak.\(id.uuidString)")
      addSubview(toggle)
      items.append(.tweak(emoji: emoji, name: name, note: note, toggle: toggle, id: id))
    }
    let allOff = library.tweaksAllOff && !tweaks.isEmpty ? textLabel("All tweaks are off", color: .secondaryLabelColor) : nil
    let (hide, label) = slimButton("Hide something", color: app.palette.accent, id: "sitePreferences.hideSomething") { [weak self, env] in
      self?.dismiss?()
      env.context.startHidePick(tabID)
    }
    items.append(.trailing(allOff, hide, label))
  }

  /// Website data's controls (`websiteDataControls`), under its title. Its site (the page's registrable one) broader than
  /// the page's host asks first: a gray line saying who it may sign out of, over Cancel (secondary) and Clear data (mild
  /// danger), slim, 8 pt apart at the end. Else one button at the end (the accent, slim, callout): "Clear site data" or
  /// "Clear data for <site>…", "Clearing…" while it clears and "Cleared" after, those two at full strength, without hover
  /// (`.simple(disabled:)`), doing nothing. Under them, what went wrong (11 pt, secondary).
  private func buildWebsiteData(site: String, profileID: UUID?) {
    if confirmingWebsiteDataClear {
      wrapped("Clearing data for \(site) may sign you out of other subdomains and services in this browser profile.")
      let font = DewType.font(13, weight: .medium)
      let cancel = slimButton("Cancel", color: .secondaryLabelColor, id: "sitePreferences.clearData.cancel", font: font) { [weak self] in
        guard let self else { return }
        self.confirmingWebsiteDataClear = false
        self.websiteDataChanged()
      }
      let confirm = slimButton("Clear data", color: .mildDanger, id: "sitePreferences.clearData.confirm", font: font) { [weak self] in
        guard let self else { return }
        self.confirmingWebsiteDataClear = false
        self.clearWebsiteData(site: site, profileID: profileID)
        self.websiteDataChanged()
      }
      items.append(.buttons([cancel, confirm]))
    } else {
      let asksFirst = site != editor.host
      let actionTitle = asksFirst ? "Clear data for \(site)" : "Clear site data"
      let title = clearingWebsiteData ? "Clearing…" : clearedWebsiteData ? "Cleared" : actionTitle
      let (button, label) = slimButton(title, color: app.palette.accent, id: "sitePreferences.clearData.action") { [weak self] in
        guard let self, !self.clearedWebsiteData, !self.clearingWebsiteData else { return }
        if asksFirst {
          self.confirmingWebsiteDataClear = true
        } else {
          self.clearWebsiteData(site: site, profileID: profileID)
        }
        self.websiteDataChanged()
      }
      if clearedWebsiteData || clearingWebsiteData {
        button.animatesHover = false
        button.scaleAmount = nil
        button.hoveredColor = app.palette.accent.opacity(0.3)
      }
      items.append(.trailing(nil, button, label))
    }
    if let websiteDataClearProblem { wrapped(websiteDataClearProblem) }
  }

  /// A gray 12 pt line that wraps (`Text(…).font(SettingsMetrics.subtitleFont).foregroundColor(.secondary)`).
  private func wrapped(_ text: String) {
    let label = WrapLabel(wrappingLabelWithString: text)
    label.font = Settings.subtitleFont
    label.textColor = .secondaryLabelColor
    addSubview(label)
    items.append(.wrapped(label))
  }

  /// `clearWebsiteData(site:profileID:)`: the site's data in the page's profile; Cleared, or what went wrong.
  private func clearWebsiteData(site: String, profileID: UUID?) {
    guard !clearedWebsiteData, !clearingWebsiteData else { return }
    clearingWebsiteData = true
    websiteDataClearProblem = nil
    Task { [weak self, env] in
      let result = await env.context.clearWebsiteData(domains: [site], profileID: profileID)
      guard let self else { return }
      self.clearingWebsiteData = false
      switch result {
      case .cleared: self.clearedWebsiteData = true
      case .partial: self.websiteDataClearProblem = "Cookies were cleared. Some other website data may still be stored."
      case .failed: self.websiteDataClearProblem = "Dew couldn't finish clearing this website's data."
      }
      self.websiteDataChanged()
    }
  }

  /// Website data's controls again for their new state, and the menu's new height.
  private func websiteDataChanged() {
    guard let target = websiteData, target.start <= items.count else { return }
    for item in items[target.start...] { remove(item) }
    items.removeSubrange(target.start...)
    buildWebsiteData(site: target.site, profileID: target.profileID)
    needsLayout = true
    superview?.needsLayout = true
    heightChanged?()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// In the title pill's popover, the id `topbar.sitePreferences` sits on the popover's content, which isn't an
  /// element: each element in it carries the id (`AccessibilityFixes.identified`). In Settings it has none and its
  /// elements keep their own.
  override func accessibilityChildren() -> [Any]? {
    AccessibilityFixes.identified(accessibilityIdentifier(), super.accessibilityChildren() ?? [])
  }

  override var isFlipped: Bool { true }

  private func section(_ text: String) {
    let label = Label(labelWithString: text)
    DewType.track(label, 11, weight: .semibold)
    addSubview(label)
    items.append(.section(label))
  }

  private func row(_ text: String, control: NSView, width: CGFloat) {
    let label = Label(labelWithString: text)
    label.font = Settings.titleFont
    addSubview(label)
    addSubview(control)
    items.append(.row(label, control, width))
  }

  /// `DewPopUpPicker(label, …)`: its menu holds the chosen item until it opens.
  private func popup(_ titles: [String], selected: Int, label: String, pick: @escaping (Int) -> Void) -> NSPopUpButton {
    let popup = LazyPopUp()
    popup.set(titles.map { LazyPopUp.Choice($0) }, selected: selected)
    popup.picked = pick
    // On its cell too: VoiceOver reads a pop-up through its cell ("Zoom", "Location"…).
    AccessibilityFixes.setLabel(label, on: popup)
    return popup
  }

  private func build() {
    websiteData = nil
    title.stringValue = editor.title
    section("Preferences")
    // The ad blocker is an extension (uBlock Origin Lite, Dew's): its popup turns it off for this site.
    if tabID != nil, let provider = env.extensions as? any ExtensionDefaultsProviding,
       let blocker = provider.adBlockerChoices.first(where: { $0.id == provider.currentAdBlocker && $0.isExtension }) {
      let label = Label(labelWithString: "Ad blocker on this site")
      label.font = Settings.titleFont
      addSubview(label)
      let (button, buttonLabel) = slimButton("\(blocker.title)", color: app.palette.accent, id: "sitePreferences.adBlocker") { [weak self, env] in
        self?.dismiss?()
        env.extensions?.toggleExtensionPopup(blocker.id)
      }
      button.setAccessibilityLabel("Ad blocker on this site")
      items.append(.trailing(label, button, buttonLabel))
    }
    let zooms = Array(5..<21).map { $0 * 10 }
    row("Zoom", control: popup(zooms.map { "\($0)%" }, selected: zooms.firstIndex(of: editor.zoomPercent) ?? 5, label: "Zoom") { [editor] in
      editor.setZoomPercent(zooms[$0])
    }, width: 80)
    section("Permissions")
    for kind in SitePermissionKind.allCases {
      let options = editor.options(kind)
      row(kind.rawValue, control: popup(options.map(\.text), selected: options.firstIndex(of: editor.permission(kind)) ?? 0, label: kind.rawValue) { [editor] in
        editor.setPermission(kind, options[$0])
      }, width: 120)
    }
    section("Compatibility")
    let agents: [String?] = [nil] + SiteUserAgent.titles.map { $0 as String? }
    row("User agent", control: popup(agents.map { $0 ?? "Dew" }, selected: agents.firstIndex(of: editor.userAgent) ?? 0, label: "User agent") { [editor] in
      editor.setUserAgent(agents[$0])
    }, width: 120)
    shownGrants = []
    if showsThirdPartyCookies { buildThirdPartyCookies() }
    if let tabID, let host = editor.host, let library = tweakLibrary { buildTweaks(library: library, host: host, tabID: tabID) }
    if showsWebsiteData, let site = editor.websiteDataSite, let profile = editor.websiteDataProfile, let profileID = Self.profileID(of: profile) {
      section("Website data")
      websiteData = (items.count, site, profileID)
      buildWebsiteData(site: site, profileID: profileID)
    }
    refresh()
  }

  /// Third-party cookies on this site (`thirdPartyCookiesControls`; pending patch 0054): only while they're blocked
  /// everywhere, on an engine that can allow them on one site.
  private var showsThirdPartyCookies: Bool {
    editor.supportsThirdPartyCookies && !env.context.boolPreference(.allowThirdPartyCookies)
  }

  /// "Third-party cookies [Blocked / Allowed]", then a line per embedded site a login pop-up let use its cookies here,
  /// with Remove.
  private func buildThirdPartyCookies() {
    let picker = popup(["Blocked", "Allowed"], selected: editor.thirdPartyCookiesAllowed ? 1 : 0, label: "Third-party cookies") { [editor] in
      editor.setThirdPartyCookiesAllowed($0 == 1)
    }
    ViewAnchors.tag(picker, "sitePreferences.thirdPartyCookies")
    row("Third-party cookies", control: picker, width: 120)
    let grants = editor.storageAccessGrants
    shownGrants = grants.map(\.site)
    for grant in grants {
      let label = WrapLabel(wrappingLabelWithString: SitePreferenceEditor.grantLine(grant))
      label.font = Settings.subtitleFont
      label.textColor = .secondaryLabelColor
      addSubview(label)
      ViewAnchors.tag(label, "sitePreferences.storageAccessGrant")
      let (button, buttonLabel) = slimButton("Remove", color: .secondaryLabelColor, id: "sitePreferences.storageAccessGrant.remove") { [editor] in
        editor.removeStorageAccessGrant(grant)
      }
      button.setAccessibilityLabel("Remove \(URL(string: grant.site)?.host() ?? grant.site)")
      items.append(.note(label, button, buttonLabel))
    }
  }

  /// The values again after an edit (Reset puts every control back).
  private func refresh() {
    let zooms = Array(5..<21).map { $0 * 10 }
    let agents: [String?] = [nil] + SiteUserAgent.titles.map { $0 as String? }
    if let library = tweakLibrary {
      for item in items {
        guard case let .tweak(_, _, _, toggle, id) = item, let tweak = library.pageTweaks(forHost: editor.host ?? "").first(where: { $0.id == id }) else { continue }
        toggle.state = library.tweakShowsOn(tweak) ? .on : .off
        toggle.isEnabled = !library.tweaksAllOff
      }
    }
    for item in items {
      guard case let .row(_, control, _) = item else { continue }
      guard let popup = control as? LazyPopUp else { continue }
      switch popup.accessibilityLabel() {
      case "Zoom": popup.show(selected: zooms.firstIndex(of: editor.zoomPercent) ?? 5)
      case "User agent": popup.show(selected: agents.firstIndex(of: editor.userAgent) ?? 0)
      case "Third-party cookies": popup.show(selected: editor.thirdPartyCookiesAllowed ? 1 : 0)
      default:
        if let kind = SitePermissionKind.allCases.first(where: { $0.rawValue == popup.accessibilityLabel() }) {
          popup.show(selected: editor.options(kind).firstIndex(of: editor.permission(kind)) ?? 0)
        }
      }
    }
    needsLayout = true
  }

  /// A tweak's, a line's or a trailing button's row height (no 26 pt floor: only `row` has one).
  private func itemHeight(_ item: Item) -> CGFloat {
    switch item {
    case let .tweak(_, name, note, toggle, _):
      let block = ceil(name.intrinsicContentSize.height) + (note.map { 1 + ceil($0.intrinsicContentSize.height) } ?? 0)
      return max(block, toggle.intrinsicContentSize.height)
    case let .text(label): return ceil(label.intrinsicContentSize.height)
    case let .trailing(label, _, buttonLabel):
      return max(label.map { ceil($0.intrinsicContentSize.height) } ?? 0, buttonLabel.intrinsicContentSize.height + 4)
    case let .buttons(pairs): return pairs.map { $0.1.intrinsicContentSize.height + 4 }.max() ?? 0
    case .section, .row, .wrapped, .note: return 0
    }
  }

  /// A `.note`'s button size (`slimButton`'s, as a trailing button's) and its line's height beside it across `width`.
  private func noteMetrics(_ label: NSTextField, _ buttonLabel: NSTextField, width: CGFloat) -> (button: CGSize, height: CGFloat) {
    let bl = buttonLabel.intrinsicContentSize
    let bs = CGSize(width: bl.width - 4 + 6 + 20, height: bl.height + 4)
    return (bs, max(wrappedHeight(label, width: max(0, width - bs.width - 8)), bs.height))
  }

  /// A wrapping line's height across `width` (the row's inner width).
  private func wrappedHeight(_ label: NSTextField, width: CGFloat) -> CGFloat {
    ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width + 4, height: .greatestFiniteMagnitude)).height ?? 0)
  }

  func height(width: CGFloat) -> CGFloat {
    // The header row is as tall as its Reset button too (`layout`'s): without it the card ended 3 pt short of the
    // reference.
    var h: CGFloat = 12 + max(ceil(title.intrinsicContentSize.height), resetLabel.intrinsicContentSize.height + 4, 15)
    if let card = suggestionCard, card.suggestion != nil { h += 10 + card.height(width: width - 28) }
    for item in items {
      switch item {
      case let .section(label): h += 10 + 10 + ceil(label.intrinsicContentSize.height)
      case let .row(_, control, _): h += 10 + max(26, control.intrinsicContentSize.height)
      case .tweak, .text, .trailing, .buttons: h += 10 + itemHeight(item)
      case let .wrapped(label): h += 10 + wrappedHeight(label, width: width - 28)
      case let .note(label, _, buttonLabel): h += 10 + noteMetrics(label, buttonLabel, width: width - 28).height
      }
    }
    // Rows under one section title are 10 pt apart too (one VStack's spacing): counted above.
    return h + 12
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let inner = bounds.width - 28
    var y: CGFloat = 12
    // The header: icon, title, Reset at the end (callout, slim; the alert color while hovered when it can reset).
    var x: CGFloat = 14
    if let host = editor.host, let url = URL(string: "https://\(host)") {
      let spec: IconSpec = editor.isPrivate ? .symbol("globe") : .favicon(page: url, fallback: "globe")
      if let drawn = IconGlyph.draw(spec, .init(color: nil, fontSize: 13, size: 15, height: 15), cache: app.commandSystem?.imageCache, offline: editor.isPrivate,
                                        appearance: appearance, scale: scale) {
        drawn.apply(to: favicon)
        favicon.contentsScale = scale
        favicon.frame = drawn.frame.offsetBy(dx: x, dy: y)
      }
      x += 15 + 6
    }
    let rl = resetLabel.intrinsicContentSize
    let rs = CGSize(width: rl.width - 4 + 20, height: rl.height + 4)
    reset.frame = CGRect(x: 14 + inner - rs.width, y: y, width: rs.width, height: rs.height)
    resetLabel.frame = CGRect(x: 8, y: 2, width: rl.width, height: rl.height)
    resetLabel.textColor = .secondaryLabelColor
    reset.color = NSColor.secondaryLabelColor.opacity(0.3)
    reset.hoveredColor = (canReset ? NSColor.mildDanger : NSColor.secondaryLabelColor).opacity(0.2)
    reset.alphaValue = canReset ? 1 : 0.5
    reset.isEnabled = canReset
    title.textColor = .labelColor
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: x - 2, y: y, width: min(ts.width, max(0, reset.frame.minX - 6 - x + 4)), height: ts.height)
    y += max(ts.height, rs.height, 15)
    if let card = suggestionCard, card.suggestion != nil {
      y += 10
      let h = card.height(width: inner)
      card.frame = CGRect(x: 14, y: y, width: inner, height: h)
      y += h
    }
    for item in items {
      switch item {
      case let .section(label):
        label.textColor = NSColor.labelColor.opacity(0.4)
        let ls = label.intrinsicContentSize
        y += 10 + 10
        label.frame = CGRect(x: 14 - 2, y: y, width: ls.width, height: ls.height)
        y += ls.height
      case let .row(label, control, width):
        y += 10
        let ch = control.intrinsicContentSize.height
        let h = max(26, ch)
        // A picker in a fixed-width slot takes the slot's whole width.
        let slotX = 14 + inner - width
        LazyPopUp.place(control, alignment: CGRect(x: slotX, y: y + (h - ch) / 2, width: width, height: ch))
        label.textColor = .labelColor
        let ls = label.intrinsicContentSize
        label.frame = CGRect(x: 14 - 2, y: y + (h - ls.height) / 2, width: min(ls.width, max(0, slotX - 10 - 14 + 4)), height: ls.height)
        y += h
      case let .tweak(emoji, name, note, toggle, _):
        y += 10
        let h = itemHeight(item)
        let ts = toggle.intrinsicContentSize
        toggle.frame = CGRect(x: 14 + inner - ts.width, y: y + (h - ts.height) / 2, width: ts.width, height: ts.height)
        let es = emoji.intrinsicContentSize
        emoji.frame = CGRect(x: 14 + (16 - es.width) / 2, y: y + (h - es.height) / 2, width: es.width, height: es.height)
        let textX: CGFloat = 14 + 16 + 8
        let textWidth = max(0, toggle.frame.minX - 8 - textX)
        let ns = name.intrinsicContentSize
        let nh = ceil(ns.height), noteH = note.map { ceil($0.intrinsicContentSize.height) } ?? 0
        let block = nh + (note == nil ? 0 : 1 + noteH)
        name.frame = CGRect(x: textX - 2, y: y + (h - block) / 2, width: min(ns.width, textWidth + 4), height: nh)
        if let note {
          let s = note.intrinsicContentSize
          note.frame = CGRect(x: textX - 2, y: name.frame.maxY + 1, width: min(s.width, textWidth + 4), height: noteH)
        }
        y += h
      case let .text(label):
        y += 10
        let s = label.intrinsicContentSize
        label.frame = CGRect(x: 14 - 2, y: y, width: min(s.width, inner + 4), height: ceil(s.height))
        y += ceil(s.height)
      case let .trailing(label, button, buttonLabel):
        y += 10
        let h = itemHeight(item)
        let bl = buttonLabel.intrinsicContentSize
        let bs = CGSize(width: bl.width - 4 + 6 + 20, height: bl.height + 4)
        button.frame = CGRect(x: 14 + inner - bs.width, y: y + (h - bs.height) / 2, width: bs.width, height: bs.height)
        buttonLabel.frame = CGRect(x: (bs.width - bl.width) / 2, y: 2, width: bl.width, height: bl.height)
        buttonLabel.textColor = .labelColor
        if let label {
          let s = label.intrinsicContentSize
          label.frame = CGRect(x: 14 - 2, y: y + (h - s.height) / 2, width: min(s.width, max(0, button.frame.minX - 14 + 4)), height: s.height)
        }
        y += h
      case let .wrapped(label):
        y += 10
        let h = wrappedHeight(label, width: inner)
        label.frame = CGRect(x: 14 - 2, y: y, width: inner + 4, height: h)
        y += h
      case let .note(label, button, buttonLabel):
        y += 10
        let (bs, h) = noteMetrics(label, buttonLabel, width: inner)
        button.frame = CGRect(x: 14 + inner - bs.width, y: y + (h - bs.height) / 2, width: bs.width, height: bs.height)
        let bl = buttonLabel.intrinsicContentSize
        buttonLabel.frame = CGRect(x: (bs.width - bl.width) / 2, y: 2, width: bl.width, height: bl.height)
        buttonLabel.textColor = .labelColor
        let lw = max(0, inner - bs.width - 8)
        let lh = wrappedHeight(label, width: lw)
        label.frame = CGRect(x: 14 - 2, y: y + (h - lh) / 2, width: lw + 4, height: lh)
        y += h
      case let .buttons(pairs):
        // 10 pt in either side of the title (no extra 3 pt: these have no padding of their own), right to left.
        y += 10
        let h = itemHeight(item)
        var x = 14 + inner
        for (button, buttonLabel) in pairs.reversed() {
          let bl = buttonLabel.intrinsicContentSize
          let bs = CGSize(width: bl.width - 4 + 20, height: bl.height + 4)
          x -= bs.width
          button.frame = CGRect(x: x, y: y + (h - bs.height) / 2, width: bs.width, height: bs.height)
          buttonLabel.frame = CGRect(x: (bs.width - bl.width) / 2, y: 2, width: bl.width, height: bl.height)
          buttonLabel.textColor = .labelColor
          x -= 8
        }
        y += h
      }
    }
  }
}

extension WebsitePreferences {
  /// An extension's own page (`chrome-extension://<id>/…`): its settings are its camera and microphone in Website
  /// settings, by its name (`ExtensionMediaEditor`), never a site's settings for its id: those would make a synced row
  /// named by the id, and their camera and microphone would reach the extension's origin too.
  static func extensionSettings(for url: URL?, app: AppState) -> (key: String, title: String)? {
    guard let url, let id = ExtensionFrames.extensionID(of: url.absoluteString) else { return nil }
    return (ExtensionMediaEditor.listKey(id), "Settings for \(SitePreferenceRow.extensionName(id, app: app))")
  }
}

/// What Site settings shows beside its list: a site's settings or an extension's.
@MainActor
protocol SiteSettingsEditorView: AnyObject {
  func height(width: CGFloat) -> CGFloat
}

extension SitePreferencesView: SiteSettingsEditorView {}

/// An extension's settings beside Site settings' list (`ExtensionMediaEditor`): as a site's (`SitePreferencesView`), its
/// icon and "Settings for <name>" with Reset, then Permissions with Camera and Microphone only. A site's other settings
/// would go to the wrong origin (`https://<id>`), make a synced site row of an extension's id, or clear its own storage.
@MainActor
final class ExtensionMediaPreferencesView: NSView, SiteSettingsEditorView {
  private let editor: ExtensionMediaEditor
  private let app: AppState
  /// An edit: the list's row may go (both back to what Default gives) or stay.
  private let edited: () -> Void
  private let icon: ExtensionIcon?
  private let title = Label(labelWithString: "")
  private let reset = StandardButton()
  private let resetLabel = Label(labelWithString: "Reset")
  private let section = Label(labelWithString: "Permissions")
  private var rows: [(kind: SitePermissionKind, label: NSTextField, popup: LazyPopUp)] = []
  private var observation: StateObservation?
  private var canReset = false

  init(editor: ExtensionMediaEditor, app: AppState, edited: @escaping () -> Void) {
    self.editor = editor
    self.app = app
    self.edited = edited
    icon = app.extensions.map { ExtensionIcon(system: $0, id: editor.extensionID, size: 15) }
    super.init(frame: .zero)
    wantsLayer = true
    if let icon { addSubview(icon) }
    DewType.track(title, 13, weight: .semibold)
    title.stringValue = editor.title
    title.lineBreakMode = .byTruncatingTail
    addSubview(title)
    DewType.track(resetLabel, 12)
    reset.content.addSubview(resetLabel)
    reset.action = { [weak self] in
      guard let self, self.editor.canReset else { return }
      self.editor.reset()
      self.edited()
    }
    reset.setAccessibilityLabel("Reset")
    ViewAnchors.tag(reset, "sitePreferences.extension.reset")
    addSubview(reset)
    DewType.track(section, 11, weight: .semibold)
    addSubview(section)
    for kind in ExtensionMediaEditor.kinds {
      let label = Label(labelWithString: kind.rawValue)
      label.font = Settings.titleFont
      addSubview(label)
      let popup = LazyPopUp()
      let options = editor.options(kind)
      popup.set(options.map { LazyPopUp.Choice($0.text) }, selected: options.firstIndex(of: editor.permission(kind)) ?? 0)
      popup.picked = { [weak self] index in
        guard let self else { return }
        self.editor.setPermission(kind, options[index])
        // Refused (the extension was uninstalled meanwhile): the picker shows what holds again.
        self.refresh()
        self.edited()
      }
      AccessibilityFixes.setLabel(kind.rawValue, on: popup)
      ViewAnchors.tag(popup, "sitePreferences.extension.\(kind == .camera ? "camera" : "microphone")")
      addSubview(popup)
      rows.append((kind, label, popup))
    }
    ViewAnchors.tag(self, "sitePreferences.extensionSettings")
    observation = StateObservation(read: { [weak self] in _ = self?.editor.revision }, changed: { [weak self] _ in self?.refresh() })
    refresh()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func refresh() {
    canReset = editor.canReset
    for row in rows {
      let options = editor.options(row.kind)
      row.popup.show(selected: options.firstIndex(of: editor.permission(row.kind)) ?? 0)
    }
    needsLayout = true
  }

  /// As `SitePreferencesView.height(width:)`: the header, Permissions' title, its two rows.
  func height(width: CGFloat) -> CGFloat {
    var h: CGFloat = 12 + max(ceil(title.intrinsicContentSize.height), resetLabel.intrinsicContentSize.height + 4, 15)
    h += 10 + 10 + ceil(section.intrinsicContentSize.height)
    for row in rows { h += 10 + max(26, row.popup.intrinsicContentSize.height) }
    return h + 12
  }

  override func layout() {
    super.layout()
    let inner = bounds.width - 28
    var y: CGFloat = 12
    var x: CGFloat = 14
    if let icon {
      icon.frame = CGRect(x: x, y: y, width: 15, height: 15)
      x += 15 + 6
    }
    let rl = resetLabel.intrinsicContentSize
    let rs = CGSize(width: rl.width - 4 + 20, height: rl.height + 4)
    reset.frame = CGRect(x: 14 + inner - rs.width, y: y, width: rs.width, height: rs.height)
    resetLabel.frame = CGRect(x: 8, y: 2, width: rl.width, height: rl.height)
    resetLabel.textColor = .secondaryLabelColor
    reset.color = NSColor.secondaryLabelColor.opacity(0.3)
    reset.hoveredColor = (canReset ? NSColor.mildDanger : NSColor.secondaryLabelColor).opacity(0.2)
    reset.alphaValue = canReset ? 1 : 0.5
    reset.isEnabled = canReset
    title.textColor = .labelColor
    let ts = title.intrinsicContentSize
    title.frame = CGRect(x: x - 2, y: y, width: min(ts.width, max(0, reset.frame.minX - 6 - x + 4)), height: ts.height)
    y += max(ts.height, rs.height, 15)
    section.textColor = NSColor.labelColor.opacity(0.4)
    let ss = section.intrinsicContentSize
    y += 10 + 10
    section.frame = CGRect(x: 14 - 2, y: y, width: ss.width, height: ss.height)
    y += ss.height
    for row in rows {
      y += 10
      let ch = row.popup.intrinsicContentSize.height
      let h = max(26, ch)
      let slotX = 14 + inner - 120
      LazyPopUp.place(row.popup, alignment: CGRect(x: slotX, y: y + (h - ch) / 2, width: 120, height: ch))
      row.label.textColor = .labelColor
      let ls = row.label.intrinsicContentSize
      row.label.frame = CGRect(x: 14 - 2, y: y + (h - ls.height) / 2, width: min(ls.width, max(0, slotX - 10 - 14 + 4)), height: ls.height)
      y += h
    }
  }
}

/// The site menu's suggestion (`SiteSuggestionCard` and `Suggestions`, in AppKit): the one Dew offers for this site, on
/// top, worked out as the menu opens; nothing when there's none. 10 pt in, primary at 5 % behind it (r8): its symbol
/// (accent, 16 pt wide) 8 pt before its title
/// (13 pt, wrapping) over its detail (11 pt, secondary); 8 pt under them and 24 pt in, its button (the accent, slim) and Not
/// now (secondary, slim) on one row when they fit, else one above the other (the button cut in its middle); 8 pt under, Never
/// suggest this (a link, caption). Taking it closes the menu; Not now and Never take the card away.
@MainActor
final class SiteSuggestionCard: NSView {
  private let suggestions: Suggestions
  private let app: AppState
  /// Closes the menu once it's taken.
  private let close: () -> Void
  private(set) var suggestion: Suggestion?
  /// The card went (Not now, Never): the menu lays itself out again without it.
  var onGone: (() -> Void)?
  private let fill = StillShapeLayer()
  private let icon = StillLayer()
  private let title = WrapLabel(wrappingLabelWithString: "")
  private let detail = WrapLabel(wrappingLabelWithString: "")
  private let take = StandardButton()
  private let takeLabel = Label(labelWithString: "")
  private let notNow = StandardButton()
  private let notNowLabel = Label(labelWithString: "Not now")
  private let never = NSButton(title: "", target: nil, action: nil)
  private var neverTarget: LinkRulesView.Target?
  private var shownOnce = false
  /// The theme's accent as the menu opened (layout reads no state).
  private let accent: NSColor

  init?(suggestions: Suggestions, site: String, app: AppState, close: @escaping () -> Void) {
    guard let suggestion = suggestions.offer(at: .site(site)) else { return nil }
    self.suggestions = suggestions
    self.app = app
    self.close = close
    self.suggestion = suggestion
    accent = app.palette.accent
    super.init(frame: .zero)
    wantsLayer = true
    fill.actions = ["path": NSNull(), "fillColor": NSNull(), "frame": NSNull()]
    layer?.addSublayer(fill)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
    layer?.addSublayer(icon)
    title.font = Settings.titleFont
    title.stringValue = suggestion.title
    detail.font = Settings.subtitleFont
    detail.textColor = NSColor.labelColor.opacity(0.62)
    detail.stringValue = suggestion.detail ?? ""
    detail.isHidden = suggestion.detail == nil
    for label in [title, detail] { label.isSelectable = false; addSubview(label) }
    for (button, label, text) in [(take, takeLabel, suggestion.actionTitle), (notNow, notNowLabel, "Not now")] {
      label.stringValue = text
      DewType.track(label, 12)
      label.textColor = .labelColor
      label.lineBreakMode = .byTruncatingMiddle
      button.content.addSubview(label)
      button.setAccessibilityLabel(text)
      addSubview(button)
    }
    take.color = accent.opacity(0.3)
    take.hoveredColor = accent.opacity(0.2)
    notNow.color = NSColor.secondaryLabelColor.opacity(0.3)
    notNow.hoveredColor = NSColor.secondaryLabelColor.opacity(0.2)
    take.action = { [weak self] in
      guard let self, let suggestion = self.suggestion else { return }
      self.suggestions.take(suggestion)
      self.close()
    }
    notNow.action = { [weak self] in
      guard let self, let suggestion = self.suggestion else { return }
      self.suggestions.dismiss(suggestion)
      self.gone()
    }
    never.isBordered = false
    never.attributedTitle = NSAttributedString(string: "Never suggest this", attributes: [
      .font: DewType.font(10), .foregroundColor: NSColor.linkColor,
    ])
    let target = LinkRulesView.Target { [weak self] in
      guard let self, let suggestion = self.suggestion else { return }
      self.suggestions.never(suggestion)
      self.gone()
    }
    neverTarget = target
    never.target = target
    never.action = #selector(LinkRulesView.Target.run)
    addSubview(never)
    let tagged: [(NSView, String)] = [(take, "sitePreferences.suggestion.take"), (notNow, "sitePreferences.suggestion.notNow"),
                                      (never, "sitePreferences.suggestion.never")]
    for (view, id) in tagged {
      view.setAccessibilityIdentifier(id)
      ViewAnchors.tag(view, id)
    }
    ViewAnchors.tag(self, "sitePreferences.suggestion")
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Once, the first time it's in a window: the suggestion counts as shown in the site menu
  /// (`suggestions.shownInSiteMenu`).
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil, !shownOnce, let suggestion else { return }
    shownOnce = true
    suggestions.shownInSiteMenu(suggestion)
  }

  private func gone() {
    suggestion = nil
    isHidden = true
    onGone?()
  }

  private static let textX: CGFloat = 10 + 16 + 8

  private func textHeight(_ label: NSTextField, width: CGFloat) -> CGFloat {
    guard !label.isHidden, !label.stringValue.isEmpty else { return 0 }
    return ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0)
  }

  private func buttonSize(_ label: NSTextField) -> CGSize {
    let l = label.intrinsicContentSize
    return CGSize(width: ceil(l.width) - 4 + 20, height: ceil(l.height) + 4)
  }

  /// Its action and Not now on one row when they fit, else one above the other (`ViewThatFits`).
  private func buttonsFit(width: CGFloat) -> Bool {
    buttonSize(takeLabel).width + 8 + buttonSize(notNowLabel).width <= width - 10 - 24
  }

  func height(width: CGFloat) -> CGFloat {
    guard suggestion != nil else { return 0 }
    let textWidth = max(0, width - Self.textX - 10)
    let t = textHeight(title, width: textWidth), d = textHeight(detail, width: textWidth)
    let text = t + (d > 0 ? 2 + d : 0)
    let take = buttonSize(takeLabel).height, not = buttonSize(notNowLabel).height
    let buttons = buttonsFit(width: width) ? max(take, not) : take + 6 + not
    return 10 + max(text, 16) + 8 + buttons + 8 + ceil(never.intrinsicContentSize.height) + 10
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    fill.frame = bounds
    fill.path = Shapes.continuous(bounds, radius: 8)
    fill.fillColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    guard let suggestion else { return }
    if let drawn = SymbolImages.image(suggestion.icon, pointSize: 13, color: accent, appearance: appearance, scale: scale) {
      drawn.apply(to: icon)
      icon.frame = CGRect(x: 10 + (16 - drawn.size.width) / 2, y: 10 + max(0, (title.font?.boundingRectForFont.height ?? 16) - drawn.size.height) / 2,
                          width: drawn.size.width, height: drawn.size.height)
    }
    let textWidth = max(0, bounds.width - Self.textX - 10)
    let t = textHeight(title, width: textWidth), d = textHeight(detail, width: textWidth)
    title.frame = CGRect(x: Self.textX - 2, y: 10, width: textWidth + 4, height: t)
    detail.frame = CGRect(x: Self.textX - 2, y: title.frame.maxY + 2, width: textWidth + 4, height: d)
    var y = 10 + max(t + (d > 0 ? 2 + d : 0), 16) + 8
    let x: CGFloat = 10 + 24
    let ts = buttonSize(takeLabel), ns = buttonSize(notNowLabel)
    if buttonsFit(width: bounds.width) {
      take.frame = CGRect(x: x, y: y, width: ts.width, height: ts.height)
      notNow.frame = CGRect(x: take.frame.maxX + 8, y: y, width: ns.width, height: ns.height)
      y += max(ts.height, ns.height)
    } else {
      take.frame = CGRect(x: x, y: y, width: min(ts.width, max(0, bounds.width - x - 10)), height: ts.height)
      notNow.frame = CGRect(x: x, y: take.frame.maxY + 6, width: ns.width, height: ns.height)
      y = notNow.frame.maxY
    }
    for (button, label) in [(take, takeLabel), (notNow, notNowLabel)] {
      let l = label.intrinsicContentSize
      label.frame = CGRect(x: 8, y: 2, width: max(0, min(l.width, button.bounds.width - 16)), height: l.height)
    }
    y += 8
    let n = never.intrinsicContentSize
    never.frame = CGRect(x: x, y: y, width: n.width, height: n.height)
  }
}
