import Foundation

/// The anchors Help's guides may point at, each with a line on what it is: what Dew Agent reads when it writes a guide, and
/// what a guide is checked against before it plays.
///
/// An id's part in `<…>` varies: `tabRow.lock.<page>` is `tabRow.lock.` and a page's id. Each is tagged with `.uiAnchor`
/// (on in every build); `.e2eFrame` tags are for E2E tests only. `UIAnchorCatalogTests` checks both ways against the
/// sources: each entry here is still tagged, and each `.uiAnchor` is described here, so a renamed control breaks the
/// build, not a guide.
extension UIAnchors {
  public struct Entry: Equatable, Sendable {
    /// The id, or its pattern with the varying part in `<…>` at the end.
    public let id: String
    public let description: String

    public init(_ id: String, _ description: String) {
      self.id = id
      self.description = description
    }

    /// The fixed part: the whole id, or what comes before `<`.
    public var prefix: String { id.firstIndex(of: "<").map { String(id[..<$0]) } ?? id }
    public var isPattern: Bool { id.contains("<") }

    public func matches(_ anchor: String) -> Bool {
      isPattern ? anchor.hasPrefix(prefix) && anchor.count > prefix.count : anchor == id
    }
  }

  /// Dew's own controls, by where they are.
  public static let shellAnchors: [Entry] = [
    // Top bar
    Entry("topbar.dewAgent", "Dew Agent, in the top bar or where the person moved it: ask Dew's assistant, about the page or about Dew."),
    Entry("topbar.splitScreen", "Side page, in the top bar or where the person moved it: opens a second page beside this one."),
    Entry("topbar.sidebarToggle", "Shows or hides the sidebar."),
    Entry("topbar.translator", "Translate, in the top bar while the page is in another language."),
    Entry("commandBar.panel", "Lazy Search's panel while it's open: its field and the results under it."),
    Entry("commandBar.field", "Lazy Search's text field, while Lazy Search is open: type a site, a page's name or a command."),
    // Sidebar
    Entry("sidebar", "The sidebar: the workspace's pages, folders and favorites."),
    Entry("sidebar.workspaceTitle", "The workspace's name at the top of the sidebar."),
    Entry("sidebar.newPage", "New Page, above the workspace's pages: opens a New Page with Lazy Search over it, to type an address, a search, a page's name or a command."),
    Entry("sidebar.newWorkspace", "New workspace: the sidebar's bottom-corner +, then New Workspace (\(Preferences.classicSidebarTitle()) on: the + under the workspaces)."),
    Entry("sidebar.allWorkspaces", "All workspaces: every workspace on one screen, to switch, search or arrange them."),
    Entry("sidebar.workspaceActions", "The row with Tidy and Clear, under the pinned pages."),
    Entry("sidebar.tidy", "Tidy: puts the workspace's related pages together, and a big group in a folder. It can be undone."),
    Entry("sidebar.cleanUp", "Clear: closes the workspace's unpinned pages. Pinned pages stay."),
    Entry("tabRow.row.<page>", "A page's row in the sidebar. Its ⋯ and Done show with the pointer on it, its pin after a moment."),
    Entry("tabRow.lock.<page>", "A page's pin, in its row once the pointer rests there a moment. Found on the page in front or under the pointer."),
    Entry("tabRow.done.<page>", "Mark as done (closes the page), in a page's row while the pointer is on it."),
    Entry("tabRow.options.<page>", "Page options (⋯), in a page's row while the pointer is on it."),
    Entry("applets", "The favorites at the top of the sidebar: sites kept there, one click away."),
    Entry("strip.pill.<item>", "A page's or a folder's pill in the sidebar's strip (the sidebar at the top): opens it; its ▾ shows what's inside."),
    Entry("strip.drawer", "A folder's drawer, hanging from its pill in the sidebar's strip: its pages as the sidebar's rows."),
    Entry("strip.workspace", "The workspace's chip at the start of the sidebar's strip (Classic sidebar off): lists the workspaces."),
    Entry("strip.newPage", "New Page, near the end of the sidebar's strip."),
    Entry("strip.allPages", "All Pages (☰), near the end of the sidebar's strip: every page of the workspace in one list."),
    Entry("sidebar.rail", "The rail down the left beside the sidebar's strip (Classic sidebar on): the workspaces, then the favorites."),
    Entry("applets.add", "Drop here to add a favorite: at the top of the sidebar while a page is dragged and there are none yet."),
    // Workspaces
    Entry("workspaceRow.toggle", "The workspace's name above its pages (Classic sidebar off): shows the other workspaces."),
    Entry("workspaceRow.settings", "Workspace settings (⋯), beside the workspace's name on hover (Classic sidebar off)."),
    Entry("workspaceTitle.more", "Workspace settings (⋯), beside the workspace's name on hover."),
    Entry("workspaceSettings.name", "The workspace's name, in its settings."),
    Entry("workspaceSettings.icon", "The workspace's icon, in its settings."),
    Entry("workspaceSettings.profile", "The workspace's profile, in its settings: workspaces on another profile have their own logins and cookies."),
    Entry("workspaceOverview.search", "The search field in All workspaces."),
    Entry("workspaceOverview.card.<workspace>", "A workspace's card in All workspaces."),
    // On a page
    Entry("findBar", "Find on page, over the top of the page."),
    // Settings
    Entry("preferences.category.<section>", "A section in the Settings window's list (General, Websites, Shortcuts, AI…)."),
    Entry("preferences.close", "Closes the Settings window."),
    Entry("preferences.shortcuts.search", "Search shortcuts, in Settings › Shortcuts: finds a command to change its keys."),
    Entry("preferences.shortcuts.row.<command>", "A command's row in Settings › Shortcuts: click its keys to record new ones."),
    Entry("preferences.shortcuts.clash.<command>", "Under a command's title in Settings › Shortcuts: the other command that has the same keys."),
    Entry("preferences.shortcuts.refused", "While recording keys in Settings › Shortcuts: why the keys just pressed can't be a shortcut (⌘Q and ⌥⌘Q quit Dew)."),
    Entry("preferences.waypoints", "Set waypoints, in Settings › Pages & Links: opens the waypoints, where links from a site open."),
    Entry("preferences.search", "Settings' search field, in the title row: finds any setting by its name and jumps to it."),
    Entry("preferences.find.<row>", "A row in Settings with no setting of its own (Default browser, Site Search, App icon…), where Settings' search jumps."),
  ]

  /// Where a setting's control is, as the person sees it: `DewSetting`'s section and title are `dew settings`'
  /// grouping and wording, not the window's.
  public struct SettingPlace: Sendable {
    /// The control's label on screen.
    public let label: String
    /// Its Settings section; nil for the Shortcuts cheat sheet.
    public let category: PreferencesCategory?
    /// When the row shows at all ("with Classic sidebar on"); nil when it always does.
    public let shownWhen: String?

    public init(_ label: String, _ category: PreferencesCategory?, shownWhen: String? = nil) {
      self.label = label
      self.category = category
      self.shownWhen = shownWhen
    }

    public var description: String {
      let place = category.map { "in Settings › \($0.name)" } ?? "in the Shortcuts cheat sheet"
      return "\(label), \(place)\(shownWhen.map { " (\($0))" } ?? "")."
    }
  }

  /// Each setting's control by key (the AI features' switches are `place(for:)`'s). `UIAnchorCatalogTests` checks
  /// each label is in the sources and the E2E (`ui/anchors`) opens each section and finds the rows that always show.
  public static let settingPlaces: [String: SettingPlace] = [
    "downloads-folder": SettingPlace("Save downloads to", .general),
    "quit-protection": SettingPlace("Ask before quitting", .general),
    "tips": SettingPlace("Tips and shortcut hints", .general),
    "reduce-hints": SettingPlace("Fewer hints", .general),
    "page-previews": SettingPlace("Page previews", .pagesAndLinks),
    "suggestions": SettingPlace("Suggestions", .general),
    "usage-stats": SettingPlace("Share usage stats", .general),
    "nightly-updates": SettingPlace("Nightly updates", .general, shownWhen: "in copies of Dew that update themselves"),
    "search-engine": SettingPlace("Search engine", .general),
    "blur-behind-search": SettingPlace("Blur behind Lazy Search", .general),
    "theme": SettingPlace("Theme", .appearance),
    "app-icon": SettingPlace("App icon", .appearance),
    "animations": SettingPlace("Animations", .appearance),
    "always-show-top-bar": SettingPlace("Always show the top bar", .appearance),
    "sidebar-position": SettingPlace("Sidebar position", .appearance),
    "address-bar-in-sidebar": SettingPlace("Address bar", .appearance),
    "sidebar-spacing": SettingPlace("Sidebar spacing", .appearance),
    "text-size": SettingPlace("Text size", .appearance),
    "url-in-title-bar": SettingPlace("Website name in the top bar", .appearance),
    "mission-control-labels": SettingPlace("Label windows in Mission Control", .appearance),
    "preview-links": SettingPlace("Show a link's address on hover", .pagesAndLinks),
    "peek-favorite-links": SettingPlace("Peek links from favorites", .pagesAndLinks),
    "peek-pinned-page-links": SettingPlace("Peek links from pinned pages", .pagesAndLinks),
    "local-projects": SettingPlace("Show the project behind local pages", .pagesAndLinks),
    "local-projects-keep-servers": SettingPlace("Keep dev servers running when Dew quits", .pagesAndLinks),
    "pinned-pages-first": SettingPlace("Keep pinned pages on top", .advanced, shownWhen: "with \(Preferences.classicSidebarTitle()) on"),
    // The row's own title (also in Waypoints' footer), so it can't drift from it.
    "link-preview": SettingPlace(LinkPreviewMode.settingTitle, .pagesAndLinks),
    "notifications": SettingPlace("Notifications from workspaces", .websiteSettings(.settings)),
    "new-page-position": SettingPlace("Open new pages at", .pagesAndLinks),
    "workspace-switch-landing": SettingPlace("When switching workspaces", .pagesAndLinks),
    "fit-wide-pages": SettingPlace("Fit pages that are slightly too wide", .pagesAndLinks),
    "auto-picture-in-picture": SettingPlace("Automatic Picture in Picture", .pagesAndLinks),
    "remember-side-page-per-workspace": SettingPlace("Remember Side Page per workspace", .pagesAndLinks),
    "third-party-cookies": SettingPlace("Third-party cookies", .websiteSettings(.settings)),
    "sign-in-prompts": SettingPlace("Sign-in prompts", .websiteSettings(.settings), shownWhen: "on an engine with FedCM"),
    "shortcut-mapping": SettingPlace("Shortcut style", .shortcuts),
    "single-key-shortcuts": SettingPlace("Single-key shortcuts", .shortcuts, shownWhen: "with the Classic shortcut style"),
    "search-from-any-app": SettingPlace("Search from anywhere", .shortcuts),
    "same-key-for-focus-mode": SettingPlace("One shortcut enters and leaves Focus mode", .shortcuts),
    "shortcut-conflicts": SettingPlace("When shortcuts clash", .shortcuts),
    "override-modifier": SettingPlace("Use Control as the override key", .shortcuts),
    "expert-mode": SettingPlace("Expert Mode", nil),
    "unload-unused-pages": SettingPlace("Unload unused pages", .advanced),
    "unload-after": SettingPlace("Unload after", .advanced, shownWhen: "with Unload unused pages on"),
    "ask-before-keep-loaded": SettingPlace("Ask before using Keep loaded", .advanced),
    "fade-unloaded-icons": SettingPlace("Fade icons of unloaded pages", .advanced),
    "high-refresh-rate": SettingPlace("High refresh rate (120 FPS)", .advanced),
    "hardware-video-on-youtube": SettingPlace("Hardware video on YouTube", .advanced),
    "preload-top-sites": SettingPlace("Preload top sites while typing", .general),
    "classic-sidebar": SettingPlace(Preferences.classicSidebarTitle(), .advanced, shownWhen: "for the accounts in its test cohort"),
    "play-protected-video-with-webkit": SettingPlace("Play protected video with WebKit", .advanced),
    "per-page-profiles": SettingPlace("Per-page profiles", .advanced),
    "stoplight-island": SettingPlace("Stoplight island", .advanced, shownWhen: "with the address bar in a sidebar on the right"),
    "developer-mode": SettingPlace("Developer mode", .advanced, shownWhen: "in a dev build, or for testers"),
    "ai": SettingPlace("Use AI", .dewAgent),
    "translation-language": SettingPlace("Translate into", .dewAgent, shownWhen: "in Page features, with AI and Reword and translate on"),
    "tidy-instructions": SettingPlace("How Tidy sorts", .dewAgent, shownWhen: "in Page features, with AI and Tidy pages on"),
    "command-line": SettingPlace(AgentSwitchText.title, PreferencesCategory.agentAccessHost),
    "continue-agents": SettingPlace("Continue agents after restarts", .dewAgent),
    "auto-collapse-ask-dew": SettingPlace("Auto-collapse Ask Dew", .dewAgent, shownWhen: "with AI and Ask Dew on"),
  ]

  /// Where `setting`'s control is: `settingPlaces`, or an AI feature's switch (its own title, under AI while AI is on).
  public static func place(for setting: DewSetting) -> SettingPlace? {
    if let place = settingPlaces[setting.key] { return place }
    guard let feature = AIFeature.synced.first(where: { $0.settingKey == setting.key }) else { return nil }
    return SettingPlace(feature.title, .dewAgent, shownWhen: feature.group == .dewAgent ? "with AI on" : "in Page features, with AI on")
  }

  /// Whether the setting `key` is changed in the Settings window, so Help's Show me where can open it there: not Expert
  /// Mode, whose switch is in the shortcuts cheat sheet.
  /// Nor one with no control anywhere (`DewSettings.noControlKeys`).
  public static func isInSettings(_ key: String) -> Bool {
    guard let setting = DewSettings.setting(key) else { return true }
    guard !DewSettings.noControlKeys.contains(setting.key) else { return false }
    guard let place = place(for: setting) else { return true }
    return place.category != nil
  }

  /// Where the person changes `setting`, as Dew Agent tells them: "Settings › Pages & Links › Preview in the mini-window
  /// first", and when the row shows ("with Classic sidebar on"). `DewSetting`'s section is `dew settings`' grouping,
  /// which isn't always the window's (Preview URL on hover is Websites there, Pages & Links on screen). A setting with
  /// no control says where it's changed instead.
  public static func whereToChange(_ setting: DewSetting) -> String {
    if let elsewhere = settingsWithoutAnchor[setting.key] { return elsewhere }
    guard let place = place(for: setting) else { return "Settings › \(setting.section)" }
    let path = place.category.map { "Settings › \($0.name) › \(place.label)" } ?? "\(place.label), in the Shortcuts cheat sheet"
    return path + (place.shownWhen.map { " (\($0))" } ?? "")
  }

  /// Each of `DewSettings.all` that has a control: where it's changed, as `settings.<key>`.
  public static var settingAnchors: [Entry] {
    DewSettings.all.compactMap { setting in
      guard settingsWithoutAnchor[setting.key] == nil, let place = place(for: setting) else { return nil }
      return Entry("settings.\(setting.key)", place.description)
    }
  }

  /// Settings with no control of their own to point at, and where they're changed instead, in the person's words:
  /// Dew Agent says it as it is (`whereToChange`), so no ids, keys or tools.
  public static let settingsWithoutAnchor: [String: String] = [
    "theme-colors": "Settings › Appearance › Theme › Personal, in the picker Personal opens",
    // A page of its own, its row Settings' search already has (`SettingsSearch.rows`, preferences.find.site-search).
    "site-search": "Settings › General › Site Search",
    "site-search-built-in": "Settings › General › Site Search, under Built in",
    // No control anywhere (`DewSettings.noControlKeys`): asked of Dew Agent.
    "favorite-rows": "Not in Settings: Dew Agent changes it when asked",
  ]

  /// Controls in a sheet over Settings, and the row on the page whose button opens that sheet (Auto mode's Configure).
  /// While the sheet is closed, a guide's step on the control points at that row, as Set waypoints… stands for the
  /// waypoints; the person opens the sheet, and the step moves to the control. Being shown (`shown(<anchor>)`) is still
  /// the control's own.
  public static let openedFrom: [String: String] = {
    var map = [
      "preferences.find.auto-sites": "preferences.find.auto-mode",
      "preferences.find.auto-sign-ins": "preferences.find.auto-mode",
      // Page features and Hindsight still open sheets.
      "settings.translation-language": "preferences.find.page-features",
      "settings.tidy-instructions": "preferences.find.page-features",
      "preferences.find.never-translate": "preferences.find.page-features",
      "preferences.find.hindsight-keep": "preferences.find.hindsight",
      "preferences.find.hindsight-export": "preferences.find.hindsight",
      "preferences.find.hindsight-skips": "preferences.find.hindsight",
    ]
    for feature in AIFeature.pageFeatures { map["settings.\(feature.settingKey)"] = "preferences.find.page-features" }
    return map
  }()

  public static var catalog: [Entry] { shellAnchors + settingAnchors }

  /// What `id` is, if guides may point at it.
  public static func describe(_ id: String) -> String? {
    catalog.first { $0.matches(id) }?.description
  }

  /// The control's name as the person reads it: a setting's label on screen, or the start of its line here, each up to
  /// the first ",", ":", "." or "(", or " while" ("Lazy Search, in the top bar: …" is Lazy Search, "Lazy Search's text
  /// field, while …" Lazy Search's text field, "High refresh rate (120 FPS)" High refresh rate). Nil when guides may not
  /// point at `id`.
  public static func name(_ id: String) -> String? {
    guard let text = settingLabel(id) ?? describe(id) else { return nil }
    var name = Substring(text)
    for end in [",", ":", ".", " (", " while"] {
      if let range = name.range(of: end) { name = name[..<range.lowerBound] }
    }
    return name.trimmingCharacters(in: .whitespaces)
  }

  /// Every name a person could call the control by: `name(_:)`, a setting's whole label ("High refresh rate (120 FPS)"),
  /// the name without a leading owner ("A page's lock" is also lock), and, where the control is one of many rows, that
  /// row's own: a Settings section's name, a command's title in Settings › Shortcuts (`commandTitle`, given the
  /// command's id), a workspace's in All workspaces (`workspaceName`, given its id). Empty when guides may not point at
  /// `id`.
  public static func names(_ id: String, commandTitle: (String) -> String? = { _ in nil },
                           workspaceName: (String) -> String? = { _ in nil }) -> [String] {
    guard let name = name(id) else { return [] }
    var names = [name]
    if let label = settingLabel(id) { names.append(label) }
    if let owner = name.range(of: #"^an? [^ ]+['’]s "#, options: [.regularExpression, .caseInsensitive]) {
      names.append(String(name[owner.upperBound...]))
    }
    func row(_ prefix: String) -> String? {
      id.hasPrefix(prefix) && id.count > prefix.count ? String(id.dropFirst(prefix.count)) : nil
    }
    if let section = row("preferences.category.") { names.append(section) }
    if let command = row("preferences.shortcuts.row."), let title = commandTitle(command) { names.append(title) }
    if let workspace = row("workspaceOverview.card."), let own = workspaceName(workspace) { names.append(own) }
    var seen: Set<String> = []
    return names.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// The label on screen of the setting `settings.<key>` names, if it has one.
  static func settingLabel(_ id: String) -> String? {
    guard id.hasPrefix("settings."), let setting = DewSettings.setting(String(id.dropFirst("settings.".count))) else { return nil }
    return place(for: setting)?.label
  }

  // MARK: Agents pointing (`dew point --ui`)

  /// Anchors guides may point at but agents may not, beyond what `personOnly` reads from the settings: a box from an
  /// agent on the switch that lets agents in would nudge the person its way.
  public static let notPointable: Set<String> = ["settings.command-line"]

  /// What only the person answers, by its tag's start: none of these is ever an anchor (`UIAnchorCatalogTests`), so no
  /// agent can point at one. A page's and an agent's permission questions, Dew Agent's question cards and the guide card's
  /// Do it for me, Setup's preview, a report's Send.
  public static let personOnlyPrefixes = ["promptModal.", "agentPermission.", "agent.question", "dewAgent.agent.question", "dewAgent.help.",
                                          "setup.preview", "report.send", "guide."]

  /// The Settings sections that are the person's alone: their account (signing in and out) and their passwords.
  public static let personsSections: Set<String> = [PreferencesCategory.account.name, PreferencesCategory.passwordManager.name]

  /// Why an agent may not point at `id`, nil when it may. The person's alone: a setting Help can't put on a card
  /// (agents' access, AI, cookies, notifications…), Clear and Done (they close pages), Settings' Account and Passwords
  /// rows, and what only the person answers. The same set `Guide.personsOwn` keeps out of Dew Agent's guides, and more:
  /// an agent's words beside them ("turn this off to go on") would sit in Dew's own overlay.
  public static func personOnly(_ id: String) -> String? {
    if notPointable.contains(id) { return "only the person turns it on" }
    if id.hasPrefix("settings.") {
      let key = String(id.dropFirst("settings.".count))
      return DewSettings.helpAccess(key) == .card ? nil : "only the person changes that setting"
    }
    if id == "sidebar.cleanUp" || id.hasPrefix("tabRow.done.") { return "it closes pages" }
    if id.hasPrefix("preferences.category."), personsSections.contains(String(id.dropFirst("preferences.category.".count))) {
      return "it's the person's account and passwords"
    }
    // Settings' search's rows: Account's and Passwords' as their tabs; AI's (Auto mode, the agents' rows, AI features) as
    // the AI settings they sit with, which Help can't put on a card either.
    if id.hasPrefix("preferences.find."), let row = SettingsSearch.entries().first(where: { $0.anchor == id }) {
      if personsSections.contains(row.tab.name) { return "it's the person's account and passwords" }
      // Agent access too, wherever its host tab is (`agentAccessHost`), and the agents' own switches with what they reveal
      // (Full access, under Let agents control Dew), which a build without AI has on Advanced.
      if row.tab.isSameTab(as: .dewAgent) || row.opens == .agentAccess || isAgentsAccess(row) {
        return "only the person changes AI and what agents may do"
      }
      // Hindsight's row and the rows in its sheet, which a build without AI has on Advanced (`hindsightHost`).
      if [row.anchor, row.revealedBy].contains(Self.hindsightRow) { return "Hindsight keeps what the person read" }
    }
    if personOnlyPrefixes.contains(where: { id.hasPrefix($0) }) { return "only the person answers it" }
    return nil
  }

  /// Settings' search's Hindsight row, whose sheet holds Keep pages for, Export and Sites you skip.
  private static let hindsightRow = "preferences.find.hindsight"

  /// Whether Settings' search's `row` is one of the switches no `dew` changes (`OutsideAgentAccess.neverFromDew`), or shows
  /// only under one.
  private static func isAgentsAccess(_ row: SettingsSearchEntry) -> Bool {
    if ["preferences.find.dew-command", "preferences.find.mcp-server"].contains(row.anchor) { return true }
    let keys = [(row.anchor, "preferences.find."), (row.revealedBy ?? "", "settings.")].compactMap { id, prefix in
      id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : nil
    }
    return keys.contains(where: OutsideAgentAccess.neverFromDew.contains)
  }

  /// Whether an agent may point at `id`: a control in the catalog that isn't the person's alone (`personOnly`).
  public static func isPointable(_ id: String) -> Bool {
    describe(id) != nil && personOnly(id) == nil
  }

  /// The catalog entries agents may point at: a pattern entry by its kind (`tabRow.done.<page>` isn't, `tabRow.lock.`
  /// is), a section's row by its name.
  public static var pointableCatalog: [Entry] {
    catalog.filter { isPointable($0.isPattern ? $0.prefix + "x" : $0.id) }
  }

  /// Anchors that were renamed, old id to new, kept a release or so: an agent naming the old one gets the new one. Lazy
  /// Search's button went (2026-12-05): New Page, which opens it, stands for it.
  public static let renamed: [String: String] = ["topbar.lazySearch": "sidebar.newPage"]

  /// `id` as it's called now: itself, or its new name if it was renamed (`renamed`).
  public static func current(_ id: String, renamed: [String: String] = renamed) -> (id: String, was: String?) {
    if let new = renamed[id] { return (new, id) }
    for (old, new) in renamed where old.hasSuffix(".") && id.hasPrefix(old) && id.count > old.count {
      return (new + id.dropFirst(old.count), id)
    }
    return (id, nil)
  }

  /// The anchors agents may point at whose ids are closest to `id` (a typo, an old name): up to `count`.
  public static func closest(_ id: String, count: Int = 3) -> [String] {
    let wanted = Array(id.lowercased())
    func distance(_ other: String) -> Int {
      let b = Array(other.lowercased())
      var row = Array(0...b.count)
      for (i, ca) in wanted.enumerated() {
        var previous = row[0]
        row[0] = i + 1
        for (j, cb) in b.enumerated() {
          let saved = row[j + 1]
          row[j + 1] = min(row[j + 1] + 1, row[j] + 1, previous + (ca == cb ? 0 : 1))
          previous = saved
        }
      }
      return row[b.count]
    }
    let ids: [String] = pointableCatalog.map(\.id)
    let scored: [(id: String, score: Int)] = ids.map { (id: $0, score: distance($0)) }
    let sorted = scored.sorted { a, b in a.score != b.score ? a.score < b.score : a.id < b.id }
    return sorted.prefix(count).map(\.id)
  }

  /// Where `id` is when it isn't on screen, and the `dew` command that shows it, if one does: what `dew point --ui`
  /// answers instead of drawing.
  public static func whereIs(_ id: String) -> (place: String, shows: String?) {
    func settings(_ category: PreferencesCategory) -> (String, String?) {
      ("in Settings › \(category.name)", "dew settings open \(category.name.split(separator: " ").first.map { $0.lowercased() } ?? "")")
    }
    if id.hasPrefix("settings."), let setting = DewSettings.setting(String(id.dropFirst("settings.".count))), let place = place(for: setting) {
      guard let category = place.category else { return ("in the Shortcuts cheat sheet", nil) }
      let (section, shows) = settings(category)
      return (section + (place.shownWhen.map { ", \($0)" } ?? ""), shows)
    }
    if id == "preferences.waypoints" { return settings(.pagesAndLinks) }
    if id.hasPrefix("preferences.shortcuts.") { return settings(.shortcuts) }
    if id.hasPrefix("preferences.") { return ("in Settings", "dew settings open") }
    if id.hasPrefix("commandBar.") { return ("in Lazy Search, while it's open", nil) }
    if id.hasPrefix("workspaceSettings.") { return ("in the workspace's settings (⋯ beside its name)", nil) }
    if id.hasPrefix("workspaceOverview.") { return ("in All workspaces", nil) }
    if id.hasPrefix("tabRow.") { return ("in the page's row, in the sidebar", nil) }
    if id == "findBar" { return ("in Find on page, while it's open", nil) }
    return ("not on screen now", nil)
  }
}
