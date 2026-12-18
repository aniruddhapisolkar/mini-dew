import AppKit
import DewCore

/// The Settings window (UI/Preferences/PreferencesModalView.swift's `PreferencesModalView`, in AppKit), 920 × 620 pt on
/// the panel glass (r18) with the panel outline, like T3 Code's and Aside's: on the left a 190 pt floating sidebar card
/// (the sidebar's embossed glass, 10 pt in from the panel's edges) holding Settings' search field and its pages, the
/// chosen one Lazy Search's raised key, the sections a gap apart with no words (as the sidebar's), Advanced on its own
/// under the last; on the right the page's name (20 pt semibold) with the ✕ (design rule K25) over the chosen page, 24
/// pt in, scrolling under that header. While the search has text its results take the page's place
/// (SettingsSearch.swift) and the header reads "Search". Never wider than the window less 40 pt (`ModalLayer`).
///
/// Every tab's page is built. The pages under them (Site Search under General, Website data under Websites, Agent access
/// under AI) open as sheets over their tab (`SettingsSheet`), as do Waypoints and every question a
/// row asks; Settings under a sheet is blurred, dimmed and out of reach.
/// Plans and usage are on for the account (billing, the private side's: `DewCoreExtras.billingIsOn`).
@MainActor
private func billingIsOn(_ env: CommandEnvironment) -> Bool {
  env.backend.map { DewExtras.core?.billingIsOn($0) == true } ?? false
}

@MainActor
final class PreferencesView: NSView {
  private let env: CommandEnvironment
  private let app: AppState
  private var selected: PreferencesCategory
  private let glass: PanelGlass
  /// The panel's clip, 1 pt in (r17): the glass is cut there, so its rim's dark line lands on the panel's edge pixel
  /// and the outline's outer half shows what's under the panel (the glass reached the bounds: a light edge where the
  /// reference is dark; as Lazy Search's `clip`).
  private let glassClip = NSView()
  private let outline = StillShapeLayer()
  /// The window's ✕ (design rule K25), the sheets' own, with its hover plate (`preferences.close`).
  private let close = SettingsPanelSheet.CloseX(identifier: "preferences.close", plate: true)
  /// The page's name over it, or "Search" while the results show.
  private let titleLabel = Label(labelWithString: "")
  /// The floating sidebar under the list: the sidebar cards' embossed glass (`EmbossedCard`), a step up from the panel.
  private let sidebarCard: EmbossedCard
  /// The page list under the search field: scrolls only when its rows don't fit (12 pages at Largest Text size), the
  /// card's inside below the field, so nothing shows past the card.
  private let listScroll = NSScrollView()
  private let listRows = ListRows()
  /// The chosen page's row is brought into the list's sight at the next layout: on opening, and on a click.
  private var revealsSelectedTab = true
  /// Settings' search: the list's field, at its top.
  private let search: PrefSearchField
  /// The held result, and the results page over the tab's while there's text.
  private var held = 0
  private var searchPage: SettingsSearchPage?
  /// Opened plain (the Dew Settings command, ⌘,), with no tab named: the field takes the focus once in the window.
  private let openedPlain: Bool
  private var focusedOnOpen = false
  /// Clicks in Settings' window: one on the field's padding gives it the keys, and passes on.
  private var clickMonitor: Any?
  /// Tab from the window or empty search field enters the shown Settings page's focusable controls.
  private var tabMonitor: Any?
  private var tabs: [Tab] = []
  /// The tab under the pointer, by its page (`ScrollHover`): the list scrolls when its rows don't fit, and AppKit's entry
  /// and exit for a row a scroll moves under or out from under a still pointer come late, out of order or not at all.
  private lazy var tabHover: ScrollHover<PreferencesCategory> = ScrollHover(listScroll, row: { [weak self] sample in
    sample.row(in: self?.tabs ?? [])?.category
  }, changed: { [weak self] old, new in
    for tab in self?.tabs ?? [] where tab.category == old || tab.category == new { tab.hovering = tab.category == new }
  })
  private var page: NSView?
  /// The tabs' accent and whether there's a tweak, read through `tabsObservation` (layout reads only what it stored).
  private var tabsObservation: StateObservation?

  private struct TabsState: Equatable {
    var accent: NSColor
    var hasTweaks: Bool
    /// Billing is on for the account: the Plan & usage tab shows.
    var hasBilling = false
  }

  static let pageHeight = SettingsMetrics.pageHeight

  init(env: CommandEnvironment, app: AppState, selected: PreferencesCategory?) {
    self.env = env
    self.app = app
    openedPlain = selected == nil
    search = PrefSearchField(app: app, placeholder: "Search settings")
    let wanted = selected ?? .general
    let missing = (wanted == .tweaks && env.context.tweakLibrary?.tweaks.isEmpty != false)
      || (wanted == .planAndUsage && (!billingIsOn(env) || AppExtras.settings == nil))
      || (wanted == .account && env.backend == nil)
    // A sub-page opens as a sheet over its tab: Site Search over General, and so on.
    let shown = missing ? .general : wanted
    self.selected = PreferencesModalView.sheetHost(shown) ?? shown
    glass = PanelGlass(app: app)
    sidebarCard = EmbossedCard(app: app)
    super.init(frame: .zero)
    Self.byEnvironment.setObject(self, forKey: env)
    pendingSheet = subPageSheet(shown)
    wantsLayer = true
    glass.cornerRadius = SettingsMetrics.sheetRadius
    glass.rimInset = 1
    glassClip.wantsLayer = true
    glassClip.layer?.masksToBounds = true
    glassClip.layer?.cornerCurve = .continuous
    glassClip.addSubview(glass)
    addSubview(glassClip)
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    // A cancel, as Esc is: back to the mini-window Settings was opened from (`ModalCenter.dismissCancelled`).
    close.action = { [weak env] in env?.modals.dismissCancelled() }
    addSubview(close)
    // At the chosen text size, live (the 52 pt header keeps its height: 26 pt at Largest fits).
    DewType.track(titleLabel, 20, weight: .semibold)
    titleLabel.textColor = .labelColor
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setAccessibilityRole(.staticText)
    titleLabel.setAccessibilityIdentifier("preferences.title")
    addSubview(titleLabel)
    sidebarCard.cornerRadius = 12
    // A level up from the panel it lies on, so it stands apart in dark and Personal themes too.
    sidebarCard.onPanel = true
    // Over the panel's glass, under the field and the rows added after it (a card's own layer sits at -1, under its
    // row's layers: here that would put it under the panel's glass).
    sidebarCard.layer?.zPosition = 0
    addSubview(sidebarCard)
    // The Shortcuts tab's search field's look, compact (primary 7 %, no focus ring), 28 tall, r7, 9 in: the list's width.
    search.compact = true
    search.compactHeight = Self.headerHeight
    search.compactRadius = 7
    search.compactInset = 9
    search.identify("preferences.search.field")
    ViewAnchors.anchor(search, "preferences.search")
    search.changed = { [weak self] in self?.searchChanged() }
    search.command = { [weak self] in self?.searchCommand($0) ?? false }
    addSubview(search)
    listScroll.drawsBackground = false
    listScroll.contentView.drawsBackground = false
    listScroll.hasVerticalScroller = true
    listScroll.autohidesScrollers = true
    listScroll.scrollerStyle = .overlay
    listScroll.verticalScrollElasticity = .none
    listScroll.documentView = listRows
    addSubview(listScroll)
    _ = tabHover
    setAccessibilityIdentifier("preferences")
    let initial = tabsState()
    makeTabs(accent: initial.accent)
    // The rows keep the theme's accent (a look picked in Appearance › Theme), and the Tweaks row comes and goes
    // with the tweaks (`isAvailable`, read again on each change).
    tabsObservation = StateObservation(value: { [weak self] in self?.tabsState() ?? TabsState(accent: .clear, hasTweaks: false) },
                                      changed: { [weak self] _ in self?.tabsChanged() })
    showPage()
    // A Text size change from outside the slider (`dew settings`, a Dew Agent card): the shown page is made again at
    // the new size. Appearance only builds its rows again in place, so the slider (its stop read again) keeps a drag;
    // a page with a field being typed in is left as it is (what's typed stays), and takes the size when shown next.
    DewType.observe(self) { [weak self] in
      guard let self, let page = self.page else { return }
      if self.selected == .appearance, let settings = page as? SettingsPage { settings.reload(); return }
      if let editor = self.window?.firstResponder as? NSView, editor.isDescendant(of: page) { return }
      self.showPage()
    }
  }

  private func tabsState() -> TabsState {
    TabsState(accent: app.palette.accent, hasTweaks: env.context.tweakLibrary?.tweaks.isEmpty == false,
              hasBilling: billingIsOn(env))
  }

  /// The list's sections in order, a gap apart (App, You, Browsing, then Advanced on its own). Tweaks, which shows once
  /// there's a tweak, is the last of its section, so its coming and going moves no other row.
  static let sections: [[PreferencesCategory]] = [
    [.general, .appearance, .dewAgent, .shortcuts],
    [.account, .planAndUsage],
    [.pagesAndLinks, .websiteSettings(.settings), .passwordManager, .profiles, .tweaks],
    [.advanced],
  ]

  private func makeTabs(accent: NSColor) {
    for tab in tabs { tab.removeFromSuperview() }
    tabs = PreferencesCategory.allCases.filter(isAvailable).map { category in
      let tab = Tab(app: app, category: category)
      tab.accent = accent
      tab.hovering = tabHover.current == category
      tab.pointerCrossed = { [weak self] in self?.tabHover.sync() }
      tab.isSelected = category.isSameTab(as: selected)
      // A tab click ends the search and drops the field's focus.
      tab.action = { [weak self] in
        self?.endSearch(unfocus: true)
        self?.select(category)
      }
      listRows.addSubview(tab)
      tab.isHidden = sheetLayer != nil
      closingLayer?.handBack(late: tab)
      return tab
    }
    needsLayout = true
    // Tabs made again under a still pointer: the hover is read again once they're laid out.
    tabHover.syncSoon()
  }

  private func tabsChanged() {
    let state = tabsState()
    // Billing turned off (signed out, or the server's word) while its page shows: Account in its place.
    if selected == .planAndUsage, !state.hasBilling { select(.account) }
    if tabs.map(\.category) != PreferencesCategory.allCases.filter(isAvailable) {
      makeTabs(accent: state.accent)
    } else {
      for tab in tabs { tab.accent = state.accent }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { NSSize(width: Self.width, height: Self.height) }

  /// The window at full size (`ModalLayer` caps its width to the browser window less 40 pt; the page side gives way).
  static let width: CGFloat = 920
  static let height: CGFloat = 620
  /// The page list's column, the hairline after it, and the page's side insets.
  static var listWidth: CGFloat {
    // Wider with bigger Text size, so its names fit (round(200 × scale), 262 at Largest); the page gives way.
    DewType.scale > 1 ? min(262, (200 * DewType.scale).rounded()) : 200
  }
  static let pageInset: CGFloat = 24
  /// The page side's header: the page's name and the ✕.
  static let pageHeaderHeight: CGFloat = 52
  /// A page's top: 8 pt of room under the header before its first group (its label, or its card), as between groups.
  static let pageTop: CGFloat = pageHeaderHeight + 8
  /// The search field's height (`SettingsSearchField.height`), at the list's top.
  static let headerHeight: CGFloat = 28
  /// The middle of the header's line: the search field's, the page name's and the ✕'s (the field 8 pt into the card).
  static let headerLine: CGFloat = 10 + 8 + headerHeight / 2
  /// A page's row in the list, as the sidebar's page rows (`Metrics.tabRowHeight`'s room).
  static var rowHeight: CGFloat { DewType.height(36) }
  /// A row's pitch: the page rows' 36 on 40, 4 pt between two keys.
  static var rowPitch: CGFloat { rowHeight + 4 }

  /// `v` on the window's pixel grid (Settings' frames are whole points at 1×; unsnapped, the drops' fractions put the
  /// close button 0.33 pt low and the rows on half points).
  private func px(_ v: CGFloat) -> CGFloat {
    let scale = window?.backingScaleFactor ?? 2
    return (v * scale).rounded() / scale
  }

  /// Tweaks shows once there's a tweak, and stays while it's open.
  private func isAvailable(_ category: PreferencesCategory) -> Bool {
    switch category {
    case .tweaks: return selected == .tweaks || env.context.tweakLibrary?.tweaks.isEmpty == false
    // Only while billing is on for the account; it stays while it's open.
    case .planAndUsage: return billingIsOn(env) && AppExtras.settings != nil
    // Account: only with Dew's server.
    case .account: return env.backend != nil
    // AI: a build without it has no AI tab; its agents' settings are in Advanced (`agentAccessHost`).
    case .dewAgent: return AppExtras.settings != nil
    default: return true
    }
  }

  /// A row's link: a sub-page opens as a sheet over this tab; another tab is shown.
  private func go(_ category: PreferencesCategory) {
    if let sub = subPageSheet(category) { present(sheet: sub) } else { select(category) }
  }

  /// Shows `category`'s tab from outside Settings' own rows (Dew Agent's out-of-credits card while Settings is open).
  func go(to category: PreferencesCategory) {
    endSearch(unfocus: true)
    select(category)
  }

  private func select(_ category: PreferencesCategory) {
    let left = selected
    selected = category
    revealsSelectedTab = true
    // Leaving Tweaks with no tweak left takes its tab away.
    if left == .tweaks, category != .tweaks, !isAvailable(.tweaks) { makeTabs(accent: tabsState().accent) }
    showPage()
  }

  private func showPage() {
    // Esc's hook (`armSheet`) from the first page on: `ModalCenter.present` cleared it as Settings opened.
    armSheet()
    env.modals.shownPreferencesCategory = shownSheet?.category ?? selected
    page?.removeFromSuperview()
    let view: NSView
    switch selected {
    case .general: view = GeneralPreferences.page(env: env, app: app) { [weak self] in self?.go($0) }
    case .appearance: view = GeneralPreferences.appearance(env: env, app: app)
    case .siteSearch: view = SiteSearchPreferences(app: app, env: env) { [weak self] in self?.select(.general) }
    case .advanced: view = GeneralPreferences.advanced(env: env, app: app) { [weak self] in self?.go($0) }
    case .pagesAndLinks: view = GeneralPreferences.pagesAndLinks(env: env, app: app) { [weak self] in self?.go($0) }
    case .dewAgent:
      // A build without AI has no AI tab: Advanced, where its agents' settings are.
      view = AppExtras.settings?.aiPage(env: env, app: app) { [weak self] in self?.go($0) }
        ?? GeneralPreferences.advanced(env: env, app: app) { [weak self] in self?.go($0) }
    case .account: view = AccountPreferences.page(env: env, app: app)
    case .planAndUsage:
      view = AppExtras.settings?.planPage(env: env, app: app) { [weak self] in self?.present(sheet: $0) }
        ?? GeneralPreferences.page(env: env, app: app) { [weak self] in self?.go($0) }
    case .shortcuts: view = ShortcutsPage(env: env, app: app)
    case .profiles: view = ProfilesPage(app: app, env: env)
    case .passwordManager: view = PasswordsPage(app: app, env: env)
    case .tweaks:
      if let library = env.context.tweakLibrary {
        view = TweaksPreferences.page(library: library, app: app)
      } else {
        view = SettingsPage(app: app, id: nil) { [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: "No tweaks yet.")])] }
      }
    case .websiteSettings(.settings):
      view = WebsitePreferences.page(env: env, app: app) { [weak self] in self?.go($0) }
    case .websiteSettings(.manageWebsiteData):
      view = WebsiteDataPreferences.page(env: env, app: app) { [weak self] in self?.select(.websiteSettings(.settings)) }
    case .agentAccess:
      view = AgentAccessPreferences.page(store: AgentGrantStore.current, app: app) { [weak self] in
        self?.select(PreferencesCategory.agentAccessHost)
      }
    }
    // Under the search's results and a sheet (or the blur easing off one), never over them.
    addUnderOverlays(view)
    view.isHidden = sheetLayer != nil || searchPage != nil
    closingLayer?.handBack(late: view)
    page = view
    for tab in tabs { tab.isSelected = tab.category.isSameTab(as: selected) }
    updateTitle()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    glassClip.frame = bounds.insetBy(dx: 1, dy: 1)
    glassClip.layer?.cornerRadius = SettingsMetrics.sheetRadius - 1
    glass.frame = CGRect(x: -1, y: -1, width: bounds.width, height: bounds.height)
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: SettingsMetrics.sheetRadius - 0.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
    let pageFrame = layoutListAndHeader()
    page?.frame = pageFrame
    searchPage?.frame = pageFrame
    sheetLayer?.frame = bounds
    closingLayer?.frame = bounds
    if pendingSheet != nil, window != nil, bounds.width > 0 {
      // Opened on a sub-page: its sheet once Settings is laid out (its still needs the page).
      DispatchQueue.main.async { [weak self] in
        guard let self, let sheet = self.pendingSheet else { return }
        self.pendingSheet = nil
        self.present(sheet: sheet, animated: false)
      }
    }
  }

  /// The page list on its floating sidebar card on the left, the page's name and the ✕ over the page on the right. The
  /// page's frame.
  private func layoutListAndHeader() -> CGRect {
    let list = Self.listWidth
    // The card, 10 pt in from the panel's edges; the field and the rows 8 pt in from the card's.
    let card = CGRect(x: 10, y: 10, width: list - 10, height: max(0, bounds.height - 20))
    sidebarCard.frame = card
    let inset = card.minX + 8
    // The field, the page's name and the ✕ share one line: their middles at `headerLine`.
    var y: CGFloat = Self.headerLine - Self.headerHeight / 2
    let fieldRight = card.maxX - 8
    // As wide as the rows under it (the chosen one's key), one left edge down the list.
    search.frame = CGRect(x: inset, y: y, width: fieldRight - inset, height: Self.headerHeight)
    y += Self.headerHeight + 12
    let rowWidth = fieldRight - inset
    // The rows' own scroll area: the card's inside from 8 pt above the first row (room for a held row's glow), in its
    // coordinates (whole points: the rows land where they did when they were the panel's own).
    let area = CGRect(x: card.minX, y: y - 8, width: card.width, height: max(0, card.maxY - 2 - (y - 8)))
    listScroll.frame = area
    var rowsBottom = y
    for (index, section) in Self.sections.enumerated() {
      let shown = section.filter { page in tabs.contains { $0.category == page } }
      guard !shown.isEmpty else { continue }
      // No words between sections: a gap, as the sidebar's sections.
      y += index == 0 ? 0 : 12
      for page in shown {
        tabs.first { $0.category == page }?.frame = CGRect(x: inset - area.minX, y: px(y) - area.minY, width: rowWidth,
                                                            height: Self.rowHeight)
        y += Self.rowPitch
        rowsBottom = y
      }
    }
    let rowsHeight = rowsBottom - area.minY + 4
    let fits = rowsHeight <= area.height
    listRows.frame = CGRect(x: 0, y: 0, width: area.width, height: max(area.height, rowsHeight))
    listScroll.verticalScrollElasticity = fits ? .none : .automatic
    // Settings opened on a page low in a list that scrolls (a short window, a large Text size): its row in sight, with
    // the held row's glow room over it and the list's 4 pt under it.
    if revealsSelectedTab, area.height > 0, let chosen = tabs.first(where: { $0.category.isSameTab(as: selected) }) {
      revealsSelectedTab = false
      let row = chosen.frame
      listRows.scrollToVisible(CGRect(x: row.minX, y: row.minY - 8, width: row.width, height: row.height + 8 + 4))
    }
    // The page side: its header (the name, the ✕), then the page under it.
    let left = list + Self.pageInset
    let pageWidth = max(0, bounds.width - left - Self.pageInset)
    let closeSize: CGFloat = 24
    // The ✕'s mark (6 pt in from its 24 pt box) ends on the cards' right edge; the page's name starts on the rows' words
    // (a row's title is 14 pt into its card, its label's frame 2 pt before that).
    close.frame = CGRect(x: bounds.width - Self.pageInset + 6 - closeSize, y: px(Self.headerLine - closeSize / 2), width: closeSize, height: closeSize)
    let titleSize = titleLabel.intrinsicContentSize
    titleLabel.frame = CGRect(x: left + 12, y: px(Self.headerLine - titleSize.height / 2), width: max(0, close.frame.minX - 10 - left - 12),
                              height: titleSize.height)
    return CGRect(x: left, y: Self.pageTop, width: pageWidth, height: max(0, bounds.height - Self.pageTop))
  }

  /// The page's name over it: the chosen page's, or "Search" while the search's results show.
  private func updateTitle() {
    let text = searchPage != nil ? "Search" : selected.name
    if titleLabel.stringValue != text {
      titleLabel.stringValue = text
      needsLayout = true
    }
  }

  /// `view` under the search's results and a sheet (or the one fading off), never over them.
  /// The list's rows, top down.
  private final class ListRows: NSView {
    override var isFlipped: Bool { true }
  }

  private func addUnderOverlays(_ view: NSView) {
    let overlays: [NSView] = [searchPage as NSView?, sheetLayer as NSView?, closingLayer as NSView?].compactMap { $0 }
    if let lowest = subviews.first(where: { sub in overlays.contains { $0 === sub } }) {
      addSubview(view, positioned: .below, relativeTo: lowest)
    } else {
      addSubview(view)
    }
  }

  // MARK: Search (`SettingsSearchPage` and its wiring)

  /// What the text finds among this build's tabs, grouped by tab in the tabs' order: the held row is the top one on
  /// screen, and ↓ goes down the page.
  private var searchResults: [SettingsSearchEntry] {
    let entries = SettingsSearch.entries(available: isAvailable).filter { SettingsSearch.shownNow($0, env: env) }
    let found = SettingsSearch.search(search.text, in: entries)
    let order = PreferencesCategory.allCases
    return found.enumerated().sorted { a, b in
      let ta = order.firstIndex { a.element.tab.isSameTab(as: $0) } ?? 0, tb = order.firstIndex { b.element.tab.isSameTab(as: $0) } ?? 0
      return ta != tb ? ta < tb : a.offset < b.offset
    }.map(\.element)
  }

  /// The text changed: the first result held, the results shown while there's text, a jump's mark gone.
  private func searchChanged() {
    held = 0
    SettingsJump.clear()
    armSheet()
    updateSearchPage()
  }

  /// The results page while there's text and no sheet is up, over the tab's page (kept, hidden, so ending the search
  /// shows it as it was); no tab lit and the tabs with no match faded meanwhile.
  private func updateSearchPage() {
    let text = search.text
    let shown = !text.isEmpty && sheetLayer == nil
    let results = shown ? searchResults : []
    if shown {
      let resultsPage: SettingsSearchPage
      if let searchPage {
        resultsPage = searchPage
      } else {
        resultsPage = SettingsSearchPage(app: app, env: env)
        resultsPage.pick = { [weak self] entry in self?.jump(to: entry) }
        // Over the tab's page, under a sheet fading off.
        if let over = closingLayer { addSubview(resultsPage, positioned: .below, relativeTo: over) } else { addSubview(resultsPage) }
        searchPage = resultsPage
      }
      held = min(held, max(0, results.count - 1))
      resultsPage.show(query: text, results: results, held: held)
    } else {
      searchPage?.removeFromSuperview()
      searchPage = nil
    }
    // Under a sheet the sheet's own hiding holds.
    if sheetLayer == nil { page?.isHidden = shown }
    for tab in tabs {
      tab.isSelected = !shown && tab.category.isSameTab(as: selected)
      tab.faded = shown && !results.contains { $0.tab.isSameTab(as: tab.category) }
    }
    updateTitle()
    needsLayout = true
  }

  /// ↑ and ↓ move the held result, Return jumps to it (`searchKey`).
  private func searchCommand(_ selector: Selector) -> Bool {
    let up = selector == #selector(NSResponder.moveUp(_:))
    let down = selector == #selector(NSResponder.moveDown(_:))
    let enter = selector == #selector(NSResponder.insertNewline(_:))
    guard up || down || enter else { return false }
    // The results on screen, which ↑, ↓ and Return walk (not a fresh search, which could differ if the account changed).
    guard let found = searchPage?.results, !found.isEmpty else { return false }
    if up {
      held = max(0, held - 1)
    } else if down {
      held = min(found.count - 1, held + 1)
    } else {
      jump(to: found[min(held, found.count - 1)])
      return true
    }
    searchPage?.held = held
    return true
  }

  /// Clears the search, so the tab's page shows again (Esc, a tab clicked, a jump); `unfocus`, the field lets go of the
  /// keys too.
  private func endSearch(unfocus: Bool) {
    if unfocus, search.isFocused { window?.makeFirstResponder(nil) }
    // With text, `changed` runs `searchChanged`: the results go.
    search.setText("")
    held = 0
    updateSearchPage()
  }

  /// To `entry`'s row: its tab, then (once the page has laid it out) scrolled a third down and marked with the guide's
  /// brackets. A row only shown while another switch is on lands on that switch; a tab's own entry only opens the tab.
  private func jump(to entry: SettingsSearchEntry) {
    // The row, or the switch that shows it while it's hidden (`SettingsSearch.landing`): its tab is the one to open.
    let chain = SettingsSearch.landing(entry, in: SettingsSearch.entries(available: isAvailable), env: env)
    let tab = chain.first?.tab ?? entry.tab
    endSearch(unfocus: true)
    if !selected.isSameTab(as: tab) { select(tab) }
    guard !entry.isTab else { return }
    let color = app.palette.accent
    let animated = env.context.boolPreference(.enableAnimations)
    // The new tab's page is laid out on the next turns: look for the row for up to half a second, while the person
    // hasn't moved on (typed again, picked another tab or result).
    let me = SettingsJump.begin()
    func attempt(_ left: Int) {
      guard let window, SettingsJump.isLatest(me), search.text.isEmpty, selected.isSameTab(as: tab) else { return }
      if let found = SettingsJump.target(chain, in: window) {
        SettingsJump.reveal(found.view, color: color, animated: animated)
        if FullKeyboardAccess.shared.isOn, let stop = SettingsPage.firstKeyStop(in: found.view) {
          window.makeFirstResponder(stop)
        }
      } else if left > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { attempt(left - 1) }
      }
    }
    DispatchQueue.main.async { attempt(16) }
  }

  /// The field takes the keys (⌘F, a plain open).
  private func focusSearch() {
    search.focus()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    clickMonitor = nil
    if let tabMonitor { NSEvent.removeMonitor(tabMonitor) }
    tabMonitor = nil
    guard window != nil else {
      SettingsJump.clear()
      return
    }
    // Pointer action: none — a click on the field's padding gives it the keys, and goes on (plumbing)
    clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
      guard let self, event.window === self.window else { return event }
      self.searchClick(at: self.convert(event.locationInWindow, from: nil))
      return event
    }
    // Pointer action: none — keys only; Tab enters the shown Settings page from the window or empty Search field,
    // and returns to Search when stepping past either end of the page.
    tabMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.keyCode == 48,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
            event.window === self.window, self.sheetLayer == nil, self.searchPage == nil,
            self.env.keyboard.recording == nil,
            let settings = self.page as? SettingsPage else { return event }
      let back = event.modifierFlags.contains(.shift)
      let stops = settings.keyStops
      // When firstResponder isn't an NSView (e.g. the window itself), stealing Tab into `settings` is safe because
      // `tabMonitor` is only installed while this modal Settings overlay is attached to the window.
      if let responder = event.window?.firstResponder as? NSView {
        if responder.isDescendant(of: settings) {
          let current: NSView = (responder as? NSTextView).flatMap { $0.isFieldEditor ? ($0.delegate as? NSView) : nil } ?? responder
          let atEdge = back ? (current === stops.first) : (current === stops.last)
          guard atEdge else { return event }
          self.search.focus()
          return nil
        }
        guard self.search.isFocused else { return event }
      }
      guard let target = back ? stops.last : stops.first else { return event }
      event.window?.makeFirstResponder(target)
      return nil
    }
    // Opened plain: the field has the focus, so typing searches at once. Opened at a named tab, a
    // sub-page or a scroll target it doesn't; ⌘F focuses it.
    guard openedPlain, !focusedOnOpen, pendingSheet == nil, sheetLayer == nil, env.settingsScrollTarget == nil else { return }
    focusedOnOpen = true
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window != nil, self.sheetLayer == nil else { return }
      self.search.focus()
    }
  }

  /// A click in Settings' window: on the field's padding (round the text) it takes the keys too.
  private func searchClick(at point: NSPoint) {
    guard sheetLayer == nil, search.frame.contains(point), !search.isFocused else { return }
    DispatchQueue.main.async { [weak self] in self?.search.focus() }
  }

  /// ⌘F, on any tab (Shortcuts' own search stays a click away): Settings' search. Not under a sheet or while a shortcut
  /// is being recorded.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
    if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f", window != nil {
      guard sheetLayer == nil, env.keyboard.recording == nil else { return super.performKeyEquivalent(with: event) }
      focusSearch()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  // MARK: Sheets over Settings (`SettingsSheet`)

  /// Each window's Settings (by its command environment), for a row that asks over it (`\.settingsSheets`).
  private static let byEnvironment = NSMapTable<CommandEnvironment, PreferencesView>.weakToWeakObjects()

  /// The Settings showing for `env`, to open a sheet over; nil outside Settings (the row then asks as before).
  static func sheets(for env: CommandEnvironment) -> PreferencesView? {
    guard let shown = byEnvironment.object(forKey: env), shown.window != nil else { return nil }
    return shown
  }

  private var sheetLayer: SettingsSheetLayer?
  private var closingLayer: SettingsSheetLayer?
  /// The sheet Settings opened with (a sub-page), shown once laid out.
  private var pendingSheet: SettingsSheet?
  /// Settings as a blurred still while a sheet is up (made as the first sheet opens, kept while another replaces it).
  private var settingsStill: CGImage?
  var shownSheet: SettingsSheet? { sheetLayer?.sheet ?? pendingSheet }

  /// Settings' own views, hidden (out of reach and of VoiceOver) under a sheet.
  private var settingsViews: [NSView] { [close, search, titleLabel, sidebarCard] + tabs + [page].compactMap { $0 } }

  /// A sub-page as a sheet over its tab (they were pages of their own, with a "‹ General" link back). Nil for a tab.
  private func subPageSheet(_ category: PreferencesCategory) -> SettingsSheet? {
    switch category {
    case .siteSearch:
      var sheet = SettingsSheet(id: "siteSearch", kind: .panel(title: "Site Search", content: SiteSearchPreferences(app: app, env: env, back: nil),
                                                                   footer: nil))
      sheet.subtitle = "Type a keyword in Lazy Search, then press Tab, to search its site."
      sheet.category = category
      return sheet
    case .websiteSettings(.manageWebsiteData):
      var sheet = SettingsSheet(id: "websiteData", kind: .panel(title: "Website data", content: WebsiteDataPreferences.page(env: env, app: app, back: nil),
                                                                    footer: nil))
      sheet.subtitle = WebsiteDataPreferences.intro
      sheet.category = category
      return sheet
    case .agentAccess:
      var sheet = SettingsSheet(id: "agentAccess",
                                    kind: .panel(title: "Agent access", content: AgentAccessPreferences.page(store: AgentGrantStore.current, app: app, back: nil),
                                                 footer: nil))
      sheet.subtitle = AgentAccessPreferences.intro
      sheet.category = category
      return sheet
    default:
      return nil
    }
  }

  /// The page shown, built again from the settings (a question over it closed).
  func reloadPage() { (page as? SettingsPage)?.reload() }

  /// Dew's sign-in card over Settings, which stays on Account.
  func signIn() {
    present(sheet: SettingsSheet(id: "signIn", kind: .signIn))
  }

  /// A question over Settings, which stays open under it. `onClose` runs after any of its buttons.
  func ask(_ id: String, _ operation: SensitiveOperation, onClose: (() -> Void)? = nil) {
    present(sheet: SettingsSheet(id: id, kind: .dialog(operation), onClose: onClose))
  }

  /// Shows `sheet` over Settings (in place of one already up).
  func present(sheet: SettingsSheet, animated: Bool = true) {
    let close: () -> Void = { [weak self] in self?.closeSheet() }
    let view: NSView
    switch sheet.kind {
    case let .panel(title, content, footer):
      view = SettingsPanelSheet(app: app, id: sheet.id, title: title, subtitle: sheet.subtitle, content: content, footer: footer,
                                contentHeight: sheet.contentHeight, close: close)
    case .dialog(let operation):
      view = DialogHost(card: dialogCard(operation, close: close))
    case .signIn:
      // Sign-in finishes late (a link, a code check): its close ends this card only, never a sheet shown since.
      let card = SignInModal(app: app, env: env, close: { [weak self, token = sheet.token] in self?.closeSheetIfShowing(token) })
      let host = DialogHost(card: card)
      ViewAnchors.tag(host, "preferences.sheet.signIn")
      view = host
    case .card(let card, _):
      view = DialogHost(card: card)
    }
    let replacing = sheetLayer
    if replacing == nil {
      // A close still easing off: done now, so the still is of Settings itself.
      finishClosing()
      settingsStill = SettingsSheetLayer.still(of: self, hiding: [glass], scale: window?.backingScaleFactor ?? 2)
    }
    let layer = SettingsSheetLayer(sheet: sheet, sheetView: view, settingsStill: settingsStill, scale: window?.backingScaleFactor ?? 2) {
      [weak self] in
      guard let self, let sheet = self.sheetLayer?.sheet else { return }
      Self.sheetClickOut(sheet, keyboardShortcut: false, close: { self.closeSheet() })
    }
    layer.frame = bounds
    addSubview(layer)
    sheetLayer = layer
    replacing?.removeFromSuperview()
    if replacing == nil {
      // The blur, the dim and the sheet come in over Settings together; Settings' own views go under the still once it's
      // in (`SettingsSheetLayer.open(over:)`).
      if animated {
        layer.open(over: settingsViews) { [weak self, weak layer] in
          guard let self, let layer, self.sheetLayer === layer else { return }
          for v in self.settingsViews { v.isHidden = true }
          SettingsSheetLayer.settle(self.settingsViews)
        }
      } else {
        for v in settingsViews { v.isHidden = true }
      }
    }
    armSheet()
    updateSearchPage()
    needsLayout = true
  }

  /// The close under way, if any, ended: its layer gone and Settings' views shown.
  private func finishClosing() {
    guard let closing = closingLayer else { return }
    closingLayer = nil
    closing.removeFromSuperview()
    SettingsSheetLayer.settle(settingsViews)
  }

  private func closeSheetIfShowing(_ token: UUID) {
    if sheetLayer?.sheet.token == token { closeSheet() }
  }

  /// Closes the sheet (Settings stays on its tab), then runs its `onClose`.
  func closeSheet() {
    guard let closing = sheetLayer else { return }
    // Opened from another sheet: that one again, in this one's place.
    if let back = closing.sheet.back {
      present(sheet: back())
      closing.sheet.onClose?()
      return
    }
    sheetLayer = nil
    settingsStill = nil
    // Settings' views take clicks again at once, kept clear until the blur has nearly eased off the still over them (one
    // copy of Settings at a time), then handed back under it; the sheet and the dim go with the blur.
    finishClosing()
    for v in settingsViews { v.isHidden = false; v.alphaValue = closing.blursLive ? 0 : 1 }
    closingLayer = closing
    closing.close(handingBackTo: settingsViews) { [weak self, weak closing] in
      guard let self, let closing, self.closingLayer === closing else { return }
      self.finishClosing()
    }
    armSheet()
    updateSearchPage()
    closing.sheet.onClose?()
  }

  /// Esc and a click on the window's backdrop reach the sheet before Settings (`ModalCenter.childClickOut`); every
  /// `ModalCenter.present` clears the hook. `dew ui state` names the sub-page a sheet shows.
  private func armSheet() {
    if sheetLayer == nil {
      // Esc in a field that takes it itself (a profile's name being typed: the old name stays) goes there; with text
      // in the search it clears it (and shows the tab again); with neither, Settings closes. Esc only: a click on the
      // window's backdrop still closes Settings.
      env.modals.childClickOut = { [weak self] keyboardShortcut in
        guard keyboardShortcut, let self else { return false }
        if self.fieldTakesEscape() { return true }
        guard !self.search.text.isEmpty else { return false }
        self.endSearch(unfocus: false)
        return true
      }
    } else {
      env.modals.childClickOut = { [weak self] keyboardShortcut in
        guard let self, let sheet = self.sheetLayer?.sheet else { return false }
        Self.sheetClickOut(sheet, keyboardShortcut: keyboardShortcut, close: { self.closeSheet() })
        return true
      }
    }
    env.modals.shownPreferencesCategory = sheetLayer?.sheet.category ?? selected
    // A sign-in link opened while the sign-in card is up asks there (BackendWiring's `handleDewURL`).
    env.modals.shownSettingsSheetID = sheetLayer?.sheet.id
  }

  /// Esc reaches Settings before the field being typed in (`KeyEventPipeline`): a field of Settings whose delegate takes
  /// `cancelOperation` gets it first. True once it took it.
  private func fieldTakesEscape() -> Bool {
    guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
          let field = editor.delegate as? NSTextField, field.isDescendant(of: self), let delegate = field.delegate else { return false }
    return delegate.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true
  }

  /// Esc or a click outside a sheet: a panel closes; a confirmation runs its Cancel button on Esc and ignores clicks, as
  /// the alert it replaces did.
  static func sheetClickOut(_ sheet: SettingsSheet, keyboardShortcut: Bool, close: () -> Void) {
    switch sheet.kind {
    case .panel, .signIn:
      close()
    case .card(_, let holdsOpen):
      if !holdsOpen() { close() }
    case .dialog(let operation):
      guard keyboardShortcut else { return }
      operation.buttons.last { $0.style == .cancelAction && $0.shortcutEnabled }?.action()
      close()
    }
  }

  /// A confirmation over Settings in the app's alert look (`ModalDialogView`, skinny or wide), each button closing it.
  private func dialogCard(_ operation: SensitiveOperation, close: @escaping () -> Void) -> NSView {
    let buttons = CommandDialogs.buttons(operation.presentedButtons { close() }, modals: env.modals)
    if operation.large {
      return WideDialog(app: app, title: operation.presentedTitle, iconSpec: operation.presentedIcon, text: operation.message,
                            buttons: buttons, identifier: "modal.dialog")
    }
    return PromptCard(app: app, title: operation.presentedTitle, iconSpec: operation.presentedIcon, text: operation.message,
                          buttons: buttons, content: operation.option.map { SensitiveOptionView(app: app, option: $0) }, keyRowAlways: false,
                          identifier: "modal.dialog")
  }

  /// A dialog over Settings with its shadow (black 25 %, 24 pt, 10 pt down), at the card's own size.
  final class DialogHost: NSView {
    private let card: NSView
    private let shadowLayer = StillShapeLayer()
    init(card: NSView) {
      self.card = card
      super.init(frame: .zero)
      wantsLayer = true
      layer?.masksToBounds = false
      shadowLayer.actions = ["shadowPath": NSNull(), "path": NSNull()]
      layer?.addSublayer(shadowLayer)
      addSubview(card)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { card.fittingSize }
    override func layout() {
      super.layout()
      card.frame = bounds
      // A card whose size follows its step (the sign-in card's `sizeChanged`): the sheet layer centers it again.
      if bounds.size != card.fittingSize { superview?.needsLayout = true }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shadowLayer.frame = bounds
      shadowLayer.shadowPath = Shapes.continuous(bounds.insetBy(dx: 1, dy: 1), radius: 17)
      shadowLayer.shadowColor = NSColor.black.cgColor
      shadowLayer.shadowOpacity = 0.25
      shadowLayer.shadowRadius = 24
      shadowLayer.shadowOffset = Shadow.offset(down: 10, for: shadowLayer)
      CATransaction.commit()
    }
  }

  /// Under a sheet, VoiceOver reads only the sheet.
  override func accessibilityChildren() -> [Any]? {
    if let sheetLayer { return [sheetLayer] }
    return super.accessibilityChildren()
  }

  /// A page's row in the list, as a sidebar page row: its icon (15 pt in a 20 pt box) and name (13 pt), the chosen one
  /// the page row's raised key tinted with the accent and a hovered one lifted in two thirds of that tint
  /// (`SettingsRowKey`); pressed, flat.
  final class Tab: NSView {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let category: PreferencesCategory
    var action: (() -> Void)?
    var isSelected = false { didSet { if isSelected != oldValue { needsLayout = true } } }
    /// No result on this page while the search's results show: the icon and name at 45 %.
    var faded = false { didSet { if faded != oldValue { needsLayout = true } } }
    /// The theme's accent, as the window last read it: the chosen and hovered keys' tint.
    var accent: NSColor = .controlAccentColor { didSet { key.accent = accent } }
    private let app: AppState
    private let key = SettingsRowKey()
    private let glyph = StillLayer()
    private let name = Label(labelWithString: "")
    var hovering = false { didSet { if hovering != oldValue { needsLayout = true } } }
    /// The pointer came onto or off this tab: the list reads the hover again from where it is (`ScrollHover`).
    var pointerCrossed: (() -> Void)?
    private var pressed = false
    private var tracking: NSTrackingArea?

    init(app: AppState, category: PreferencesCategory) {
      self.app = app
      self.category = category
      super.init(frame: .zero)
      wantsLayer = true
      layer?.masksToBounds = false
      key.accent = accent
      addSubview(key)
      layer?.addSublayer(glyph)
      // At the Text size, the list widening and its rows growing with it (`listWidth`, `rowHeight`).
      DewType.track(name, 13)
      name.stringValue = category.name
      name.lineBreakMode = .byTruncatingTail
      // The row's name, no text of its own (the row is the button).
      name.setAccessibilityElement(false)
      addSubview(name)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      setAccessibilityLabel(category.name)
      setAccessibilityIdentifier("preferences.category.\(category.name)")
      ViewAnchors.tag(self, "preferences.category.\(category.name)")
      Pointer.button(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      key.frame = bounds
      key.state = isSelected ? .chosen : hovering ? .hovered : .rest
      key.pressed = pressed
      let color = isSelected ? NSColor.labelColor : NSColor.labelColor.opacity(0.85)
      if let drawn = IconGlyph.draw(category.icon, .init(color: color, fontSize: DewType.icon(15), weight: .regular, size: 20, height: 20), cache: nil, offline: true,
                                        appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        drawn.apply(to: glyph)
        glyph.contentsScale = window?.backingScaleFactor ?? 2
        // On the window's pixel grid (on a half it drew a pixel off and blurred).
        glyph.frame = TextPixels.snapped(drawn.frame.offsetBy(dx: 8, dy: (bounds.height - 20) / 2), in: self)
      }
      name.textColor = color
      glyph.opacity = faded ? 0.45 : 1
      name.alphaValue = faded ? 0.45 : 1
      let ns = name.intrinsicContentSize
      let x: CGFloat = 8 + 20 + 8
      name.frame = CGRect(x: x, y: (bounds.height - ns.height) / 2, width: max(0, min(ns.width, bounds.width - x - 6)), height: ns.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hovering = true } }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { if let pointerCrossed { pointerCrossed() } else { hovering = false } }
    // Pointer action: none — a button (pressed, the key goes flat)
    override func mouseDown(with event: NSEvent) { pressed = true; needsLayout = true }
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      pressed = false
      needsLayout = true
      if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }

    /// VoiceOver's press, as a click.
    override func accessibilityPerformPress() -> Bool {
      action?()
      return action != nil
    }
  }
}

/// Settings › General (UI/Preferences/GeneralPreferencesView.swift's `GeneralPreferencesView`): Basics (default browser,
/// downloads, quitting, hints), Search (the engines, Site Search, the blur) and Look (the theme, animations, the top bar).
@MainActor
enum GeneralPreferences {
  /// `GeneralPreferencesView.siteSearchValue`: beside Site Search's chevron, how many keywords are the person's own and
  /// how many built-in ones are turned off ("2 of your own, 1 off"); nothing while neither.
  static func siteSearchValue(_ own: Int, off: Int) -> String? {
    let parts = (own == 0 ? [] : ["\(own) of your own"]) + (off == 0 ? [] : ["\(off) off"])
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }

  /// Basics' "Nightly updates" (`GeneralPreferencesView`): only in builds that carry a beta feed
  /// (`NightlyUpdates.isAvailable`), the switch read from and written to `NightlyUpdates` (app-wide, standard defaults).
  static func nightlyUpdatesRows() -> [Settings.Row] {
    guard NightlyUpdates.isAvailable() else { return [] }
    return [
      Settings.Row(title: "Nightly updates", subtitle: "New versions every 3 hours. May have more bugs.",
                       control: .toggle(id: nil, disabled: false, disabledValue: false, get: { NightlyUpdates.isOn() },
                                        set: { NightlyUpdates.set($0) })),
    ]
  }

  static func page(env: CommandEnvironment, app: AppState, navigate: @escaping (PreferencesCategory) -> Void) -> NSView {
    let ctx = env.context
    let settings = env.settings
    weak var page: SettingsPage?
    let pref = { (key: AppPreference) -> Settings.Control in
      .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(key) }, set: { ctx.setBoolPreference(key, $0) })
    }
    let built = SettingsPage(app: app, id: "general") {
      let status = ctx.defaultBrowserStatus
      let folder = ctx.downloadsFolder
      // A custom engine (or one only Dew's older builds offered) shows as the pick, not an empty menu.
      let engines = SearchEngine.settingsChoices(current: settings.settings.preferredSearchEngine)
      let nightly = nightlyUpdatesRows()
      return [
        // The essentials first, in one card with no label: the default browser (the one place it's set; Pages & Links
        // only says when its links skip it), where downloads go, and quitting.
        Settings.Group(title: nil, footer: nil, rows: [
          Settings.Row(title: "Default browser", subtitle: status.isDew ? "Dew is your default browser." : "Links from other apps open in another browser.",
                           control: status.isDew ? .none : .button(title: "Set as default", prominent: false, id: "setDefault") {
                             // Once macOS's prompt is answered, the row reads the status again (`status = ctx.defaultBrowserStatus`).
                             Task { @MainActor in
                               _ = await ctx.makeDefaultBrowser()
                               page?.reload()
                             }
                           }),
          Settings.Row(title: "Import from another browser", subtitle: "Bring over bookmarks, history and more from Chrome or another browser.",
                       control: .button(title: "Import…", prominent: false, id: "importBrowser") {
                         env.modals.present(.syncBrowserView(importTypes: nil))
                       }),
          Settings.Row(title: "Save downloads to", subtitle: nil, control: .picker(id: "advanced.downloadLocation",
            titles: [(folder ?? Preferences.defaultDownloadsFolder).lastPathComponent, "Other", "Ask each time"],
            selected: { folder != nil ? 0 : 2 }, pick: { index in
              switch index {
              case 0: ctx.downloadsFolder = folder ?? Preferences.defaultDownloadsFolder
              case 2: ctx.downloadsFolder = nil
              default:
                let panel = DownloadFolderPanel.make(message: "Choose a new downloads folder", directory: folder)
                panel.begin { response in
                  MainActor.assumeIsolated {
                    guard response == .OK, let url = panel.url else { return }
                    ctx.downloadsFolder = url
                  }
                }
              }
            }), controlAccessibilityID: "preferences.advanced.downloadLocation", pickerDividersBefore: [2], pickerSymbols: [0: "folder"]),
          Settings.Row(title: "Ask before quitting",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { !settings.settings.blockAccidentalQuitProtection },
                                            set: { settings.settings.blockAccidentalQuitProtection = !$0 })),
        ]),
        Settings.Group(title: "Import", footer: nil, rows: [
          Settings.Row(title: "Import from another browser",
                       subtitle: "Bring over bookmarks, history, cookies, passwords, extensions, and open pages.",
                       control: .button(title: "Import…", prominent: false, id: "importBrowser") {
                         env.modals.present(.syncBrowserView(importTypes: nil), keyboardShortcut: false)
                       }),
        ]),
        // Everything about Lazy Search: where it searches, Site Search's keywords, loading ahead, and its blur.
        Settings.Group(title: "Lazy Search", footer: nil, rows: [
          Settings.Row(title: "Search engine", control: .picker(id: nil, titles: engines.map(\.displayTitle),
            selected: { engines.firstIndex(of: settings.settings.preferredSearchEngine) ?? 0 },
            pick: { settings.settings.preferredSearchEngine = engines[$0] })),
          Settings.Row(title: "Save browsing and search history",
                       subtitle: "Save new visits and searches on this Mac. Turning this off also pauses Hindsight captures.",
                       control: .toggle(id: nil, disabled: false, disabledValue: false,
                                        get: { app.preferences.savesBrowsingHistory },
                                        set: { app.preferences.savesBrowsingHistory = $0 })),
          // `SettingsLinkRow`: on to Site Search, its own keywords' count beside the chevron.
          Settings.Row(title: "Site Search", subtitle: "Type a keyword, then Tab, to search one site: “yt” for YouTube.",
                           control: .link(value: siteSearchValue(settings.settings.siteSearchShortcuts.count,
                                                           off: SiteSearchKeywords.shownOff(settings.settings).count), id: "general.siteSearch") {
                             navigate(.siteSearch)
                           }),
          Settings.Row(title: "Preload top sites while typing",
                           subtitle: "Off in private browsing.",
                           control: pref(.preloadTopSites)),
          Settings.Row(title: "Blur behind Lazy Search",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { settings.settings.allowBlurBehindModals },
                                            set: { settings.settings.allowBlurBehindModals = $0 })),
        ]),
        Settings.Group(title: "Tips and suggestions", footer: nil, rows: [
          Settings.Row(title: "Tips and shortcut hints",
                           // The one Tips switch (`enableNudges`, as `dew settings tips`): off, no tour offer, no hints and no
                           // shortcut nudges. The row keeps its id from when it was bound to `reduceHints`, which it no longer writes.
                           control: .toggle(id: "Fewer hints", disabled: false, disabledValue: false, get: { ctx.boolPreference(.enableNudges) },
                                            set: { ctx.setBoolPreference(.enableNudges, $0) })),
          // `reduceHints` (`dew settings reduce-hints`): fewer tips and no shortcut nudges while Tips is on, and tooltips
          // and page previews wait 1.5 s whatever Tips is. It keeps the id of its old title ("Fewer hints" is Tips' id).
          Settings.Row(title: "Fewer hints", subtitle: "Fewer tips, and tooltips wait a little longer.",
                           control: .toggle(id: "Reduce informational hints", disabled: false, disabledValue: false, get: { ctx.boolPreference(.reduceHints) },
                                            set: { ctx.setBoolPreference(.reduceHints, $0) })),
          Settings.Row(title: "Suggestions", subtitle: "Dew suggests a change when you repeat something.",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.suggestions) },
                                            set: { ctx.setBoolPreference(.suggestions, $0) })),
        ]),
        Settings.Group(title: "Privacy", footer: nil, rows: [
          // GeneralPreferencesView's "Share usage stats" (docs/analytics.md): the switch AppState hands to the analytics client.
          Settings.Row(title: "Share usage stats", subtitle: "Tells the Dew team which features you use. Never your pages, sites or typing.",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.shareUsageStats) },
                                            set: { ctx.setBoolPreference(.shareUsageStats, $0) }),
                           // Its ⓘ: What Dew shares over Settings (`UsageStatsSheet`).
                           info: { [weak env, weak app] in
                             guard let env, let app else { return }
                             PreferencesView.sheets(for: env)?.present(sheet: UsageStatsSheet.sheet(app: app))
                           }),
        ]),
      ] + (nightly.isEmpty ? [] : [Settings.Group(title: "Updates", footer: nil, rows: nightly)])
    }
    // Coming back from System Settings (or a link router's own) reads the default browser again.
    built.reloadsOnActivation()
    // Nightly updates moved by the server's channel while the page is open (`NightlyUpdates.applyServerChannel`).
    built.reloads(on: NightlyUpdates.didChange)
    page = built
    return built
  }

  /// Appearance's second card: motion, the top bar and Mission Control's labels (`SettingsSearch`'s extras name it too).
  static let windowGroup = SettingsSearch.appearanceWindowGroup
  static let animationsLine = SettingsSearch.animationsLine
  static let missionControlLine = SettingsSearch.missionControlLine

  /// Settings › Appearance (General's Look, on a page of its own): Text size, then the theme, the app icon, the
  /// sidebar's side and its spacing as pictures, then motion, the top bar and Mission Control's labels, and the buttons.
  static func appearance(env: CommandEnvironment, app: AppState) -> NSView {
    let ctx = env.context
    // `ThemePickerRow`: the setup's pictures of each look, on its example app, drawn once each and shown as stills
    // (`SettingsLookPicture`; `DEW_SETTINGS_LIVE_PREVIEWS=1` keeps the live copy); Custom's card opens the
    // theme picker. `AppIconPickerRow`: Dew's Dock icon, light or dark with the Mac. Each made once for the page (they
    // observe what they show), not on each call of the rows' size closures: a layout made three of each, each Theme row
    // five setup pictures.
    let theme = ThemePickerRow(app: app, selection: .init(get: { ctx.colorScheme }, set: { ctx.colorScheme = $0 }),
                                   thumbnail: { look, w in SettingsLookPicture(app: app, look: look, width: w) },
                                   editCustom: { ctx.showThemePicker() }, locked: ctx.themeLockedByIncognito)
    let homepageBackground = HomepageBackgroundRow(app: app)
    let appIcon = AppIconPickerRow(app: app, choices: AppIconController.shared.choices)
    // Every window's, this Mac's only (`SidebarPlacement`, `SidebarSpacing`): Theme's cards.
    let sidebar = SidebarPlacementPickerRow(app: app, context: ctx)
    let address = SidebarChoiceRow(app: app, context: ctx, kind: .address)
    let sidebarSpacing = SidebarChoiceRow(app: app, context: ctx, kind: .spacing)
    let sizes = TextSize.allCases
    let built = SettingsPage(app: app, id: "appearance") {
      theme.showWorkspaceTheme(app.currentWorkspace?.theme != nil)
      // First, on a card of its own: it shows as the page opens (Look's picture rows would push it below the fold),
      // and a slider sits apart from Look's pictures and Window's switches. Dew's own text only; this Mac's only.
      return [
        Settings.Group(title: SettingsSearch.appearanceTextGroup, footer: nil, rows: [
          Settings.Row(title: "Text size", subtitle: SettingsSearch.textSizeLine,
                       control: .slider(id: "textSize", titles: sizes.map(\.title),
                                        selected: { sizes.firstIndex(of: ctx.textSize) ?? 1 },
                                        pick: { k in if sizes.indices.contains(k) { ctx.textSize = sizes[k] } })),
        ]),
        Settings.Group(title: "Look", footer: nil, rows: [
          Settings.Row(title: "Theme", custom: { width in (theme, theme.height(width: width)) }, customIsLive: true),
          Settings.Row(title: "Homepage background", custom: { width in (homepageBackground, homepageBackground.height(width: width)) }, customIsLive: true),
          Settings.Row(title: "App icon", custom: { width in (appIcon, appIcon.height(width: width)) }, customIsLive: true),
          Settings.Row(title: "Sidebar position", custom: { width in (sidebar, sidebar.height(width: width)) }, customIsLive: true),
        ] + (ctx.sidebarPlacement.isHorizontal ? [] : [
          Settings.Row(title: "Address bar", custom: { width in (address, address.height(width: width)) }, customIsLive: true),
        ]) + [
          Settings.Row(title: "Sidebar spacing", custom: { width in (sidebarSpacing, sidebarSpacing.height(width: width)) }, customIsLive: true),
        ]),
        Settings.Group(title: Self.windowGroup, footer: nil, rows: [
          Settings.Row(title: "Animations", subtitle: Self.animationsLine,
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.enableAnimations) },
                                            set: { ctx.setBoolPreference(.enableAnimations, $0) })),
        ] + (ctx.sidebarPlacement.topBarHidesWithSidebar || ctx.sidebarAddressSelected ? [] : [
          // Not with the sidebar at the top, where the top bar goes with the sidebar (`SidebarPlacement.topBarHidesWithSidebar`).
          Settings.Row(title: "Always show the top bar", subtitle: "When off, hover the top of the window to show it.",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { !ctx.boolPreference(.enableAutoHideTopbar) },
                                            set: { ctx.setBoolPreference(.enableAutoHideTopbar, !$0) })),
        ]) + (ctx.sidebarPlacement.isHorizontal ? [
          // The strip's own hide (the column's is its button in the title row; the strip has none): off, it waits past the
          // window's edge and comes in from it, as the hidden sidebar does (`setLeftPanel`, floating).
          Settings.Row(title: "Always show the tab bar",
                       subtitle: "When off, hover the \(ctx.sidebarPlacement == .bottom ? "bottom" : "top") of the window to show it.",
                       control: .toggle(id: nil, disabled: false, disabledValue: false,
                                        get: { ctx.chrome.leftPanelShowing && !ctx.chrome.leftPanelFloating },
                                        set: { ctx.setLeftPanel(showing: $0, floating: !$0) })),
        ] : []) + (ctx.sidebarAddressSelected ? [] : [
          Settings.Row(title: "Website name in the top bar", subtitle: "Hover it to see the full address.",
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.showUrlInTitleBar) },
                                            set: { ctx.setBoolPreference(.showUrlInTitleBar, $0) })),
        ]) + [
          // "Dew is here" on each window in Mission Control (`MissionControlOverlays`), this Mac's only.
          Settings.Row(title: "Label windows in Mission Control", subtitle: Self.missionControlLine,
                           control: .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(.missionControlOverlay) },
                                            set: { ctx.setBoolPreference(.missionControlOverlay, $0) })),
        ]),
        // "Your buttons": edited in the bars themselves (Settings closes).
        Settings.Group(title: "Buttons", footer: nil, rows: [
          Settings.Row(title: "Your buttons",
                           control: .button(title: "Customize", prominent: false, id: "editButtons") { ctx.customizeButtons() }),
        ] + buttonResets(env: env, app: app)),
      ]
    }
    // The theme alert's Change Theme opens the page at Look, Theme first.
    if env.settingsScrollTarget == "settings.theme" {
      built.opensScrolledTo = ("Look", { env.settingsScrollTarget = nil })
    }
    return built
  }

  /// Under Buttons, while something differs from Dew's own: Reset buttons (every place, the sidebar's rows, page rows
  /// and the hidden parts; Customize Buttons' panel shows only the bars) and Reset icons (the commands' icons, which only
  /// Dew Agent and `dew buttons` set). Each asks first, then applies as `dew buttons reset` / `reset-icons` does: synced,
  /// with a toast whose Undo puts it back (`DewCommands.resetButtons`). Read here, so the page's observation shows and
  /// hides them as the layout changes.
  static func buttonResets(env: CommandEnvironment, app: AppState) -> [Settings.Row] {
    let layout = app.preferences.buttonLayout
    func confirm(_ edit: ButtonEdit, icons: Int?) {
      let reset: @MainActor () -> Void = { [weak app] in if let app { DewCommands.resetButtons(edit, app: app) } }
      if let sheets = PreferencesView.sheets(for: env) {
        sheets.ask(edit == .reset ? "resetButtons" : "resetIcons", AlertCatalog.resetButtons(icons: icons, reset: reset, cancel: {}))
      } else {
        env.modals.present(.sensitiveOperation(AlertCatalog.resetButtons(icons: icons, reset: reset, cancel: {})))
      }
    }
    var rows: [Settings.Row] = []
    if !layout.placesAreStandard {
      rows.append(Settings.Row(title: "Button layout",
                               control: .button(title: "Reset buttons", prominent: false, id: "resetButtons") { confirm(.reset, icons: nil) }))
    }
    if !layout.icons.isEmpty {
      let count = layout.icons.count
      rows.append(Settings.Row(title: "Command icons",
                               control: .button(title: "Reset icons (\(count))", prominent: false, id: "resetIcons") {
                                 confirm(.resetIcons, icons: count)
                               }))
    }
    return rows
  }

  /// Settings › Advanced (`AdvancedPreferencesView`): Performance (unloading pages, fading their icons, 120 FPS's menu,
  /// hardware video on YouTube; preloading moved to General › Lazy Search), Experimental (the workspace row, protected
  /// video in WebKit), and in a build without AI, History (Hindsight, `HindsightSettings`).
  static func advanced(env: CommandEnvironment, app: AppState, navigate: @escaping (PreferencesCategory) -> Void) -> NSView {
    let ctx = env.context
    let pref = { (key: AppPreference) -> Settings.Control in
      .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(key) }, set: { ctx.setBoolPreference(key, $0) })
    }
    // Hindsight's group, in a build without AI (whose AI page has it).
    let hindsightState = HindsightSettingsState()
    weak var built: SettingsPage?
    let history = { () -> [Settings.Group] in
      guard PreferencesCategory.hindsightHost == .advanced, let hindsight = env.context.hindsight else { return [] }
      return [HindsightSettings.group(hindsight, app: app, env: env, state: hindsightState) { built }]
    }
    // In a build without AI, Advanced hosts the outside agent list and access controls.
    let agentsState = AgentsSettingsState()
    let agents = { () -> [Settings.Group] in
      guard PreferencesCategory.agentAccessHost == .advanced else { return [] }
      return [AgentsSettings.group(env: env, app: app, state: agentsState, title: "Outside agents", footer: nil, navigate: navigate)]
    }
    let page = SettingsPage(app: app, id: "advanced") {
      [
        Settings.Group(title: "Performance", footer: nil, rows: [
          Settings.Row(title: "Unload unused pages",
                           control: pref(.enableAutomaticPageSuspension)),
          // "Keep loaded"'s warning (`BrowserActions.setKeepLoaded`): the way back from its "Don't ask again". Off is the
          // person's alone: another agent's click leaves it on (`DewSettings.askBeforeKeepLoaded`).
          Settings.Row(title: "Ask before using Keep loaded", subtitle: "Off once you choose Keep loaded and don't ask again.",
                       control: .toggle(id: nil, disabled: false, disabledValue: false,
                                        get: { ctx.boolPreference(.askBeforeKeepingLoaded) },
                                        set: { on in
                                          if !on, AgentInput.refuse(DewSettings.askBeforeKeepLoadedRefusal) { return }
                                          ctx.setBoolPreference(.askBeforeKeepingLoaded, on)
                                        })),
          Settings.Row(title: "Fade icons of unloaded pages", control: pref(.onlyColorLoadedTabIcons)),
          // Off, Always or When plugged in (`HighRefreshRate`). It switches at once on an engine with
          // Chromium patch 0027; otherwise it asks for a restart.
          Settings.Row(title: "High refresh rate (120 FPS)", subtitle: "On ProMotion displays.",
                           control: .picker(id: "High refresh rate (120 FPS)", titles: HighRefreshRate.allCases.map(\.title),
                                            selected: { HighRefreshRate.allCases.firstIndex(of: ctx.highRefreshRate) ?? 0 },
                                            pick: { index in
                                              let mode = HighRefreshRate.allCases[index]
                                              guard mode != ctx.highRefreshRate else { return }
                                              guard !ctx.setHighRefreshRate(mode) else { return }
                                              if let sheets = PreferencesView.sheets(for: env) {
                                                sheets.ask("preferencesChanged", AlertCatalog.preferencesChangedQuestion(env: env))
                                              } else {
                                                env.modals.present(.modalAlert(AlertCatalog.preferencesChanged(env: env, laterReturnsTo: .advanced), large: false))
                                              }
                                            })),
          Settings.Row(title: "Hardware video on YouTube",
                           subtitle: YouTubeVideoCodec.hardwareDecodesAV1 ? "This Mac already plays YouTube's AV1 in hardware."
                             : "Uses less battery. Reload YouTube to apply.",
                           control: .toggle(id: nil, disabled: YouTubeVideoCodec.hardwareDecodesAV1, disabledValue: false,
                                            get: { ctx.boolPreference(.preferHardwareVideoOnYouTube) },
                                            set: { ctx.setBoolPreference(.preferHardwareVideoOnYouTube, $0) })),
        ]),
        Settings.Group(title: "Experimental", footer: nil, rows: (ctx.showsClassicSidebar ? [
          // Only for the accounts with its flag (`DewFlag.classicSidebar`).
          Settings.Row(title: Preferences.classicSidebarTitle(),
                           subtitle: "Off puts workspaces in a row under the title and gives pinned pages their own section.",
                           control: pref(.classicSidebar)),
        ] + lockedPagesFirst(env: env) : []) + [
          Settings.Row(title: "Play protected video with WebKit",
                           subtitle: "Falls back to Chromium, then Safari or Chrome, if a streaming site can't play.",
                           control: pref(.playProtectedVideoWithWebKit)),
          // `BrowserLibrary.ownProfileID(of:)`: the page's menu gets a Profile list (`TabRowMenu.profileItems`).
          Settings.Row(title: "Per-page profiles", subtitle: "Set a page's profile from its menu. Other pages use their workspace's.",
                           control: pref(.perPageProfiles)),
        ] + (ctx.offersStoplightIsland ? [
          Settings.Row(title: "Stoplight island", subtitle: SettingsSearch.stoplightIslandLine, control: pref(.stoplightIsland)),
        ] : [])),
      ] + agents() + history() + (ctx.showsDeveloperMode ? [
        // Developer mode (`DeveloperMode`): only where its switch shows (a dev build, or an account with the flag).
        Settings.Group(title: "Developer", footer: nil, rows: [
          Settings.Row(title: "Developer mode", subtitle: "Adds a Developer menu and Lazy Search tools for testing pages and extensions.",
                           control: pref(.developerMode)),
        ]),
      ] : [])
    }
    built = page
    // Opened for the switch (`settingsScrollTarget`): the page opens at Developer.
    if env.settingsScrollTarget == "settings.developer-mode" {
      page.opensScrolledTo = ("Developer", { env.settingsScrollTarget = nil })
    }
    return page
  }

  /// Under Classic sidebar, nested, while it's on (it was Pages & Links' Pages group): off, the Locked section keeps
  /// locked pages on top (`PinnedSection`). Turning it on asks first, over Settings.
  static func lockedPagesFirst(env: CommandEnvironment) -> [Settings.Row] {
    let ctx = env.context
    guard ctx.boolPreference(.classicSidebar) else { return [] }
    return [
      Settings.Row(title: "Keep pinned pages on top",
                       control: .toggle(id: "Auto-order locked pages", disabled: false, disabledValue: false,
                                        get: { ctx.boolPreference(.orderedPinnedTabList) }, set: { on in
                                          if on {
                                            // Over Settings, which stays open on this page (it closed for good when the alert
                                            // replaced it). The page reads the switch again when the question closes.
                                            let alert = AlertCatalog.pinnedAtTheTop(context: ctx)
                                            if let sheets = PreferencesView.sheets(for: env) {
                                              sheets.ask("lockedAtTheTop", alert) { sheets.reloadPage() }
                                            } else {
                                              env.modals.present(.sensitiveOperation(alert))
                                            }
                                          } else {
                                            ctx.setBoolPreference(.orderedPinnedTabList, false)
                                          }
                                        })),
    ]
  }

  /// Settings › Pages & Links (`PagesAndLinksPreferencesView`): links from other apps (where they preview and go), hover
  /// and peek, and pages.
  static func pagesAndLinks(env: CommandEnvironment, app: AppState, navigate: @escaping (PreferencesCategory) -> Void) -> NSView {
    let ctx = env.context
    let editor = app.commandSystem?.sitePreferences.map { SitePreferenceEditor(host: nil, store: $0.store, engine: $0.engine) }
    let pref = { (key: AppPreference) -> Settings.Control in
      .toggle(id: nil, disabled: false, disabledValue: false, get: { ctx.boolPreference(key) }, set: { ctx.setBoolPreference(key, $0) })
    }
    // The new waypoint being typed, kept by the tab while its sheet closes and opens again.
    let ruleState = LinkRulesState()
    // Kept across the page's builds (`customIsLive`): a switch flipped elsewhere refreshes the rows in place, so it slides.
    let appsRow = KeptSettingsRow()
    weak var page: SettingsPage?
    let built = SettingsPage(app: app, id: "pagesAndLinks") {
      let status = ctx.defaultBrowserStatus
      let routes = status.routesLinksToDew
      let modes = LinkPreviewMode.allCases
      var links: [Settings.Row] = []
      // The default browser is set in General only: while Dew isn't it, the group says what that means for its rows.
      let linksFooter: String? = status.isDew ? nil
        : routes ? "These settings apply to links your router sends to Dew."
        : "Dew isn't your default browser, so links from other apps skip these settings. Set it in General."
      // Read here so a pick in Waypoints' footer (the same setting) shows on this row when the sheet closes.
      _ = ctx.linkPreviewMode
      var preview = Settings.Row(title: LinkPreviewMode.settingTitle, subtitle: LinkPreviewMode.settingSubtitle,
                                     control: .picker(id: "Preview links in the mini-window first", titles: modes.map(\.title),
                                                      selected: { modes.firstIndex(of: ctx.linkPreviewMode) ?? 0 }, pick: { ctx.linkPreviewMode = modes[$0] }),
                                     unavailable: !routes)
      // Help's and agents' anchor on the picker (`.uiAnchor("settings.link-preview")`): the `link-preview` setting.
      preview.controlFrameID = "settings.link-preview"
      links.append(preview)
      // Waypoints (`LinkRulesRow`): the count and the button that opens the rules in a sheet
      // over Settings. The row isn't grayed while Dew doesn't get the links, so its rules can still be seen, grayed.
      _ = ctx.archivedWorkspaces.count   // the count's paused part follows archiving
      var waypoints = Settings.Row(title: LinkRulesCopy.title, subtitle: LinkRulesCopy.subtitle,
                                       control: .button(title: "Set waypoints", prominent: false, id: "linkRules.manage") {
                                         guard let sheets = PreferencesView.sheets(for: env) else { return }
                                         sheets.present(sheet: Waypoints.sheet(app: app, env: env, editor: editor, state: ruleState, routes: routes) {
                                           sheets.closeSheet()
                                           navigate(.general)
                                         })
                                       })
      waypoints.buttonValue = LinkRulesCopy.summary(ctx)
      waypoints.buttonValueID = "preferences.linkRules.summary"
      // Help's and agents' anchor on the button (`.uiAnchor("preferences.waypoints")`, dew point --ui).
      waypoints.controlFrameID = "preferences.waypoints"
      links.append(waypoints)
      // The apps a page's link may open without asking: its own card, not Links from other apps (whose footer, about the
      // default browser, isn't true of it).
      let apps = appsRow.show(ctx.appsOpenedWithoutAsking) {
        AppsOpenedWithoutAskingView(app: app, context: ctx) { page?.reload() }
      } height: { $0.height(width: $1) }
      let appsRows = [Settings.Row(title: AppsOpenedWithoutAskingView.title, custom: { width in (apps, apps.height(width: width)) },
                                   customIsLive: true)]
      // Fitting a page to its pane (it was in Websites; Keep pinned pages on top sits under Classic sidebar in Advanced).
      let positions = NewPagePosition.allCases
      let switchLandings = WorkspaceSwitchLanding.allCases
      let classic = ctx.boolPreference(.classicSidebar)
      // Read here so a change made elsewhere (`dew settings`, Dew Agent's card, sync) updates the row.
      _ = ctx.newPagePosition
      _ = ctx.workspaceSwitchLanding
      let pages = [
        Settings.Row(title: "Open new pages at",
                     subtitle: classic ? "Classic sidebar always opens new pages at the bottom." : SettingsSearch.newPagePositionLine,
                     control: .picker(id: "Open new pages at", titles: positions.map(\.title),
                                      selected: { positions.firstIndex(of: ctx.newPagePosition) ?? 0 },
                                      pick: { ctx.newPagePosition = positions[$0] }),
                     unavailable: classic),
        Settings.Row(title: "When switching workspaces",
                     subtitle: SettingsSearch.workspaceSwitchLandingLine,
                     control: .picker(id: "When switching workspaces", titles: switchLandings.map(\.title),
                                      selected: { switchLandings.firstIndex(of: ctx.workspaceSwitchLanding) ?? 0 },
                                      pick: { ctx.workspaceSwitchLanding = switchLandings[$0] })),
        Settings.Row(title: "Fit pages that are slightly too wide",
                         control: .toggle(id: "Fit pages that are slightly too wide", disabled: false, disabledValue: false,
                                          get: { ctx.boolPreference(.automaticPageWidthFit) },
                                          set: { ctx.setBoolPreference(.automaticPageWidthFit, $0) })),
        // A video playing with sound floats when its page is left (`AutoPictureInPictureController`).
        Settings.Row(title: "Automatic Picture in Picture", subtitle: SettingsSearch.autoPictureInPictureLine,
                         control: .toggle(id: "Automatic Picture in Picture", disabled: false, disabledValue: false,
                                          get: { ctx.boolPreference(.automaticPictureInPicture) },
                                          set: { ctx.setBoolPreference(.automaticPictureInPicture, $0) })),
        // Per-workspace loose Side Page memory (`WorkspaceSidePageMemory`): off collapses loose Side Pages on switch.
        Settings.Row(title: "Remember Side Page per workspace", subtitle: SettingsSearch.rememberSidePagePerWorkspaceLine,
                         control: .toggle(id: "Remember Side Page per workspace", disabled: false, disabledValue: false,
                                          get: { ctx.boolPreference(.rememberSidePagePerWorkspace) },
                                          set: { ctx.setBoolPreference(.rememberSidePagePerWorkspace, $0) })),
      ]
      return [
        Settings.Group(title: "Links from other apps", footer: linksFooter, rows: links),
        Settings.Group(title: AppsOpenedWithoutAskingView.group, footer: nil, rows: appsRows),
        Settings.Group(title: "Hover and peek", footer: nil, rows: [
          // The sidebar's page previews (they were in General): every hover setting in one place.
          Settings.Row(title: "Page previews", subtitle: "Hover a page in the sidebar.", control: pref(.pagePreviews)),
          Settings.Row(title: "Show a link's address on hover",
                           control: .toggle(id: "Preview URL", disabled: false, disabledValue: false, get: { ctx.boolPreference(.showLinksOnHover) },
                                            set: { ctx.setBoolPreference(.showLinksOnHover, $0) })),
          Settings.Row(title: "Peek links from favorites", subtitle: "Other sites open over the favorite. ⌘-click opens a page.",
                           control: pref(.peekFavoriteLinks)),
          Settings.Row(title: "Peek links from pinned pages", subtitle: "Other sites open over the pinned page. ⌘-click opens a page.",
                           control: pref(.peekPinnedPageLinks)),
        ]),
        Settings.Group(title: "Pages", footer: nil, rows: pages),
        // On localhost pages, which folder serves them.
        Settings.Group(title: "Pages from this Mac", footer: nil, rows: [
          Settings.Row(title: "Show the project behind local pages",
                           subtitle: "On localhost pages, Dew reads which folder serves them. Nothing leaves your Mac.",
                           control: pref(.localProjects)),
          Settings.Row(title: "Keep dev servers running when Dew quits",
                           subtitle: "Applies only to servers Dew started.",
                           control: pref(.localProjectsKeepServers)),
        ]),
      ]
    }
    page = built
    return built
  }
}

/// What Pages & Links' "Always open in" reads as it's made (`LinkRulesView`): its rules, the workspaces they can name,
/// the archived ones (a paused rule), the current one (the add row's pick). Of a workspace only what the rows show (its
/// name with its icon, and whether it's Dew's own or incognito): a page loading, opening or being visited changes
/// its summary's count and time, and the list made again for that took the keys from the field being typed in.
struct LinkRulesKey: Equatable {
  struct Place: Equatable {
    var id: UUID
    var title: String
    var isSpecial: Bool
    var isPrivate: Bool

    init(_ workspace: WorkspaceSummary) {
      id = workspace.id
      title = IconText.titleWithIcon(workspace)
      isSpecial = workspace.isSpecial
      isPrivate = workspace.isPrivate
    }
  }

  var workspaces: [Place]
  var archived: [Place]
  var rules: [LinkRule]
  var current: UUID?
}

/// A hand-made Settings row kept across its page's builds (`Settings.Row.customIsLive`): it holds the row's view and
/// makes it again only when `key` (what that view reads as it's made) changed. So a switch flipped elsewhere on the
/// page refreshes the rows in place and slides, and the row itself still follows what it shows.
@MainActor
final class KeptSettingsRow: NSView {
  private var content: NSView?
  private var sameKey: (Any) -> Bool = { _ in false }
  private var measure: (CGFloat) -> CGFloat = { _ in 0 }

  /// The row with its view for `key`: the one it holds while `key` is the same, else a new one from `make`. A field of
  /// the old view that had the keys hands them to the new view's field of the same id (`resumeID`), with what was typed
  /// in it and where the caret was. When the new view has that field, the old one goes without ending its editing to
  /// its delegate: a field that saves when its editing ends (an Air Traffic rule's) doesn't save half-typed words.
  func show<Key: Equatable, Content: NSView>(_ key: Key, make: () -> Content,
                                             height: @escaping (Content, CGFloat) -> CGFloat) -> KeptSettingsRow {
    if content == nil || !sameKey(key) {
      sameKey = { ($0 as? Key) == key }
      let typing = content.flatMap(Self.typing(in:))
      let made = make()
      if let typing, Self.field(typing.id, in: made) != nil { typing.field.delegate = nil }
      content?.removeFromSuperview()
      addSubview(made)
      content = made
      measure = { [weak made] width in made.map { height($0, width) } ?? 0 }
      needsLayout = true
      if let typing { Self.resume(typing, in: made) }
    }
    return self
  }

  /// What a field is found again by in the new view: its `identifier` when it has one (a field whose accessibility id
  /// carries what it shows, as an Air Traffic rule's carries its text, sets one that stays), else its accessibility id.
  static func resumeID(_ field: NSTextField) -> String {
    if let id = field.identifier?.rawValue, !id.isEmpty { return id }
    return field.accessibilityIdentifier()
  }

  /// Runs `rebuild` (a page's groups made again around its kept rows) and gives the keys back to the field in `view`
  /// that had them, so a focused field keeps them through its page's update. A kept row moved into a new group's row
  /// leaves the window for a moment, and that ends its field's editing: it ends without the field's delegate (nothing
  /// half-typed saved, nothing it does on an end), then the keys come back to the field of the same id (`resumeID`, the
  /// same field or a new one) with its words and caret. A field still editing afterwards is left as is.
  static func keepingKeys(in view: NSView, _ rebuild: () -> Void) {
    guard let typing = typing(in: view) else { return rebuild() }
    let delegate = typing.field.delegate
    typing.field.delegate = nil
    rebuild()
    // A field that went with its view keeps the nil `show` gave it.
    if typing.field.window != nil, typing.field.delegate == nil { typing.field.delegate = delegate }
    guard let window = view.window else { return }
    if typing.field.window === window, let editor = typing.field.currentEditor(), window.firstResponder === editor { return }
    resume(typing, in: view)
  }

  private typealias Typing = (id: String, field: NSTextField, text: String, selection: NSRange)

  /// A field in `view` with the keys: its id (`resumeID`), the field, its words and the selection in it.
  private static func typing(in view: NSView) -> Typing? {
    guard let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor,
          let field = editor.delegate as? NSTextField, field.isDescendant(of: view) else { return nil }
    let id = resumeID(field)
    guard !id.isEmpty else { return nil }
    return (id, field, field.stringValue, editor.selectedRange())
  }

  /// The keys back in the field of `view` with that id (none: they stay where they went).
  private static func resume(_ typing: Typing, in view: NSView) {
    guard let window = view.window, let field = field(typing.id, in: view) else { return }
    if field.stringValue != typing.text { field.stringValue = typing.text }
    if window.firstResponder !== field.currentEditor() { window.makeFirstResponder(field) }
    guard let editor = field.currentEditor() else { return }
    let length = (field.stringValue as NSString).length
    let start = min(typing.selection.location, length)
    editor.selectedRange = NSRange(location: start, length: min(typing.selection.length, length - start))
  }

  private static func field(_ id: String, in view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, field.isEditable, resumeID(field) == id { return field }
    for sub in view.subviews { if let found = field(id, in: sub) { return found } }
    return nil
  }

  func height(width: CGFloat) -> CGFloat { measure(width) }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    content?.frame = bounds
  }
}

extension NSView {
  /// Runs `body` on the view and hands it back (a builder's side effect).
  @discardableResult
  func with(_ body: (Self) -> Void) -> Self {
    body(self)
    return self
  }
}
