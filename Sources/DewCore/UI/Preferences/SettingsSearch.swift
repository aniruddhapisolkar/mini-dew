import Foundation

/// Settings' search: every row of the Settings window a
/// person may look for, by the words on screen, so typing in the title row's field lists them and a pick jumps to the
/// row. `SettingsSearchSourceTests` checks each label and subtitle is written in the Settings sources, and that every
/// row there is here or on `unsearched`.
public struct SettingsSearchEntry: Equatable, Sendable {
  /// What the row's view is tagged (`.uiAnchor`): `settings.<key>` for a setting `dew settings` knows, else
  /// `preferences.find.<id>`; a tab's own entry is `preferences.category.<name>`.
  public var anchor: String
  /// The row's title as shown.
  public var label: String
  /// The tab it's on.
  public var tab: PreferencesCategory
  /// The group's label over its card; nil for a row in a card without one (AI's switch, Shortcuts).
  public var group: String?
  /// The row's gray line as shown (weighed least).
  public var subtitle: String
  /// Words it's asked for by that the screen doesn't say ("dark mode" for Theme), weighed below the label.
  public var keywords: String
  /// The `dew settings` key, for a row whose control the results show live.
  public var settingKey: String?
  /// A row that shows only while another is on: that one's anchor. The jump lands there while the row is hidden.
  public var revealedBy: String?
  /// A row that opens a page of its own (Site Search, Website data, Agent access).
  public var opens: PreferencesCategory?

  public init(anchor: String, label: String, tab: PreferencesCategory, group: String? = nil, subtitle: String = "",
              keywords: String = "", settingKey: String? = nil, revealedBy: String? = nil, opens: PreferencesCategory? = nil) {
    self.anchor = anchor; self.label = label; self.tab = tab; self.group = group; self.subtitle = subtitle
    self.keywords = keywords; self.settingKey = settingKey; self.revealedBy = revealedBy; self.opens = opens
  }

  /// "General › Look", the gray line under a result.
  public var path: String { isTab ? "Tab" : [tab.name, group].compactMap { $0 }.joined(separator: " › ") }
  /// A tab's own entry (Profiles, Passwords & AutoFill): the jump opens the tab and lights nothing; its place reads "Tab".
  public var isTab: Bool { anchor.hasPrefix("preferences.category.") }
}

@MainActor
public enum SettingsSearch {
  /// A setting's row: the label and tab come from `UIAnchors.place(for:)` (what Dew Agent's guides point at), the rest from
  /// here. Keyed by `dew settings` key.
  struct Extra {
    var group: String?
    var subtitle = ""
    var keywords = ""
    var revealedBy: String?
  }

  /// Settings › Appearance's second card (motion, the top bar, Mission Control's labels), under Look, and its rows' lines.
  public static let appearanceWindowGroup = "Window"
  /// Settings › Appearance's Text card (Text size, `TextSize`) and its row's line.
  public static let appearanceTextGroup = "Text"
  public static let textSizeLine = "Dew's own text. Web pages keep their own zoom."
  public static let sidebarSpacingLine = "Vertical space between pages and folders in the sidebar."
  public static let animationsLine = "Smooth motion when the sidebar slides and pages open."
  public static let stoplightIslandLine = "With the address bar in the right sidebar, hover in the top-left corner to show window controls."
  public static let missionControlLine = "Shows Dew's icon and workspace on each one when windows aren't grouped by app."
  /// Settings › Pages & Links' apps a page's link may open without asking, and its card.
  public static let appsWithoutAskingTitle = "Apps a page can open without asking"
  /// Pages & Links' Open new pages at row's line.
  public static let newPagePositionLine = "Where new pages appear in the list."
  /// Pages & Links' When switching workspaces row's line.
  public static let workspaceSwitchLandingLine = "New page opens ready to search. Esc returns to your last page."
  /// Pages & Links' Automatic Picture in Picture row's line.
  public static let autoPictureInPictureLine = "A video playing with sound floats in a small window when you leave its page or Dew."
  /// Pages & Links' Remember Side Page per workspace row's line.
  public static let rememberSidePagePerWorkspaceLine = "Reopens a workspace's Side Page when you return. When off, switching workspaces closes it."
  /// AI › Dew Agent's Auto-collapse Ask Dew row's line.
  public static let autoCollapseAskDewLine = "Closes the panel when you switch pages, open a new one or change workspace."
  public static let appsWithoutAskingGroup = "Opening other apps"

  static let extras: [String: Extra] = [
    // General
    "quit-protection": Extra(keywords: "quit close confirm accident"),
    "tips": Extra(group: "Tips and suggestions", keywords: "hints nudges notes"),
    // Was "Reduce informational hints" (still searched for).
    "reduce-hints": Extra(group: "Tips and suggestions", subtitle: "Fewer tips, and tooltips wait a little longer.",
                          keywords: "reduce informational hints tooltips nudges"),
    "page-previews": Extra(group: "Hover and peek", subtitle: "Hover a page in the sidebar.", keywords: "hover preview thumbnail"),
    "suggestions": Extra(group: "Tips and suggestions", subtitle: "Dew suggests a change when you repeat something."),
    "usage-stats": Extra(group: "Privacy", subtitle: "Tells the Dew team which features you use. Never your pages, sites or typing.",
                         keywords: "analytics telemetry"),
    "nightly-updates": Extra(group: "Updates", subtitle: "New versions every 3 hours. May have more bugs.",
                             keywords: "beta update channel"),
    "search-engine": Extra(group: "Lazy Search", keywords: "google duckduckgo bing kagi default"),
    "blur-behind-search": Extra(group: "Lazy Search", keywords: "blur soften focus"),
    "theme": Extra(group: "Look", keywords: "appearance colours colors light dark mode night personal"),
    "app-icon": Extra(group: "Look", subtitle: "Shown in the Dock while Dew is open.", keywords: "dock"),
    "animations": Extra(group: appearanceWindowGroup, subtitle: animationsLine, keywords: "motion reduce speed snappy"),
    "address-bar-in-sidebar": Extra(group: "Look", keywords: "move url bar website left right side"),
    "sidebar-position": Extra(group: "Look", keywords: "left right side"),
    "sidebar-spacing": Extra(group: "Look", subtitle: sidebarSpacingLine,
                             keywords: "compact spacious density height rows vertical"),
    "text-size": Extra(group: appearanceTextGroup, subtitle: textSizeLine,
                       keywords: "font bigger smaller larger zoom readable accessibility"),
    "always-show-top-bar": Extra(group: appearanceWindowGroup, subtitle: "When off, hover the top of the window to show it.", keywords: "toolbar hide"),
    "url-in-title-bar": Extra(group: appearanceWindowGroup, subtitle: "Hover it to see the full address.", keywords: "url address domain"),
    "mission-control-labels": Extra(group: appearanceWindowGroup, subtitle: missionControlLine),
    "downloads-folder": Extra(keywords: "download folder save location"),
    // Pages & Links
    "link-preview": Extra(group: "Links from other apps", subtitle: LinkPreviewMode.settingSubtitle),
    "preview-links": Extra(group: "Hover and peek", keywords: "url status bar"),
    "peek-favorite-links": Extra(group: "Hover and peek", subtitle: "Other sites open over the favorite. ⌘-click opens a page.", keywords: "favorite applet"),
    "peek-pinned-page-links": Extra(group: "Hover and peek", subtitle: "Other sites open over the pinned page. ⌘-click opens a page.", keywords: "locked page"),
    "pinned-pages-first": Extra(group: "Experimental", keywords: "pinned tabs locked pages",
                                revealedBy: "settings.classic-sidebar"),
    // Websites
    "notifications": Extra(group: "Across all websites", subtitle: "Each website still asks first.",
                           keywords: "alerts"),
    "new-page-position": Extra(group: "Pages", subtitle: newPagePositionLine,
                               keywords: "new tab open top bottom start end order list sidebar"),
    "workspace-switch-landing": Extra(group: "Pages", subtitle: workspaceSwitchLandingLine,
                                      keywords: "workspace switch swipe change landing new page tab last visited"),
    "fit-wide-pages": Extra(group: "Pages", keywords: "zoom shrink narrow window"),
    "auto-picture-in-picture": Extra(group: "Pages", subtitle: autoPictureInPictureLine, keywords: "pip float video mini player"),
    "remember-side-page-per-workspace": Extra(group: "Pages", subtitle: rememberSidePagePerWorkspaceLine,
                                              keywords: "side page split screen workspace switch collapse close hide reopen"),
    "third-party-cookies": Extra(group: "Across all websites", subtitle: "Some sites need them, like Microsoft Teams.",
                                 keywords: "privacy tracking"),
    // Shortcuts
    "shortcut-mapping": Extra(keywords: "keyboard keys classic traditional modern"),  // Old name: Classic's, still searched for
    "single-key-shortcuts": Extra(keywords: "keyboard letter", revealedBy: "settings.shortcut-mapping"),
    "search-from-any-app": Extra(keywords: "global hotkey spotlight"),
    "same-key-for-focus-mode": Extra(keywords: "keyboard"),
    "shortcut-conflicts": Extra(subtitle: "Which wins when a website uses the same keys.", keywords: "keyboard conflict"),
    "override-modifier": Extra(keywords: "keyboard fn function control"),
    // Advanced
    "unload-unused-pages": Extra(group: "Performance", keywords: "memory ram sleep tabs"),
    "ask-before-keep-loaded": Extra(group: "Performance", subtitle: "Off once you choose Keep loaded and don't ask again.",
                                    keywords: "keep loaded warning ask again battery"),
    "fade-unloaded-icons": Extra(group: "Performance", keywords: "loaded"),
    "high-refresh-rate": Extra(group: "Performance", subtitle: "On ProMotion displays.", keywords: "fps promotion battery"),
    "hardware-video-on-youtube": Extra(group: "Performance", keywords: "av1 battery"),
    "preload-top-sites": Extra(group: "Lazy Search",
                               subtitle: "Off in private browsing.",
                               keywords: "preload prerender lazy search command bar faster speed"),
    "classic-sidebar": Extra(group: "Experimental", keywords: "sidebar new layout"),
    "play-protected-video-with-webkit": Extra(group: "Experimental", keywords: "drm netflix streaming safari"),
    "per-page-profiles": Extra(group: "Experimental", keywords: "page profile account sign in cookies separate"),
    "stoplight-island": Extra(group: "Experimental", subtitle: stoplightIslandLine),
    "developer-mode": Extra(group: "Developer", subtitle: "Adds a Developer menu and Lazy Search tools for testing pages and extensions.", keywords: "qa debug testing tools menu"),
    // AI
    "ai": Extra(keywords: "dew agent artificial intelligence"),
    "translation-language": Extra(group: AIFeature.Group.reading.rawValue, keywords: "language translate",
                                  revealedBy: "settings.\(AIFeature.rewrite.settingKey)"),
    "tidy-instructions": Extra(group: AIFeature.Group.organizing.rawValue, keywords: "tidy rules sort",
                               revealedBy: "settings.\(AIFeature.tidyTabs.settingKey)"),
    "command-line": Extra(group: "Outside agents", keywords: "allow agents connect setup install dew command cli mcp skill claude desktop codex cursor gemini opencode devin windsurf vscode vs code connected"),
    "continue-agents": Extra(group: "Outside agents", subtitle: "Agents working when Dew updates or quits carry on when it opens again.",
                             keywords: "restart update quit crash resume dew agent"),
    "auto-collapse-ask-dew": Extra(group: AIFeature.Group.dewAgent.rawValue, subtitle: autoCollapseAskDewLine,
                                   keywords: "close hide collapse sidebar agent panel switch page tab new page workspace",
                                   revealedBy: "settings.\(AIFeature.chat.settingKey)"),
  ]

  /// Rows with no `dew settings` key, tagged `preferences.find.<id>`, in page order per tab; and Site Search's, a page
  /// of its own whose list is the `site-search` key.
  static let rows: [SettingsSearchEntry] = [
    // General's first card, with no label over it.
    SettingsSearchEntry(anchor: "preferences.find.import-browser", label: "Import from another browser", tab: .general, keywords: "Chrome Safari bookmarks history migrate"),
    SettingsSearchEntry(anchor: "preferences.find.default-browser", label: "Default browser", tab: .general),
    SettingsSearchEntry(anchor: "preferences.find.browsing-history", label: "Save browsing and search history", tab: .general,
                        group: "Lazy Search", keywords: "privacy recording tracking visits pause disable hindsight"),
    SettingsSearchEntry(anchor: "preferences.find.homepage-background", label: "Homepage background", tab: .appearance, group: "Look",
                        subtitle: "Shown on new pages and empty workspaces.",
                        keywords: "wallpaper image photo picture upload custom backdrop new page new tab"),
    SettingsSearchEntry(anchor: "preferences.find.site-search", label: "Site Search", tab: .general, group: "Lazy Search",
                        subtitle: "Type a keyword, then Tab, to search one site: “yt” for YouTube.", keywords: "keywords shortcuts",
                        settingKey: "site-search", opens: .siteSearch),
    // Shows while the sidebar is a strip (Sidebar position at the top or the bottom); otherwise the jump lands on that.
    SettingsSearchEntry(anchor: "preferences.find.always-show-tab-bar", label: "Always show the tab bar", tab: .appearance,
                        group: appearanceWindowGroup, keywords: "strip pills hide sidebar top bottom",
                        revealedBy: "settings.sidebar-position"),
    SettingsSearchEntry(anchor: "preferences.find.buttons", label: "Your buttons", tab: .appearance, group: "Buttons",
                        keywords: "toolbar customize"),
    // Under Buttons while the layout or the icons differ from Dew's own (`shownNow`).
    SettingsSearchEntry(anchor: "preferences.find.reset-buttons", label: "Button layout", tab: .appearance, group: "Buttons",
                        keywords: "reset default buttons sidebar page rows toolbar"),
    SettingsSearchEntry(anchor: "preferences.find.reset-icons", label: "Command icons", tab: .appearance, group: "Buttons",
                        keywords: "reset default icons symbols emoji"),
    SettingsSearchEntry(anchor: "preferences.find.auto-mode", label: "Auto mode", tab: .dewAgent, group: AIFeature.Group.dewAgent.rawValue,
                        subtitle: "Asks only when unsure. Payments always ask.",
                        revealedBy: "settings.\(AIFeature.chat.settingKey)"),
    // In Auto mode's sheet: while the sheet is closed the jump lands on Auto mode's row, whose Configure opens it.
    SettingsSearchEntry(anchor: "preferences.find.auto-sites", label: AISettingsSheets.AutoMode.sitesTitle, tab: .dewAgent,
                        group: AIFeature.Group.dewAgent.rawValue, subtitle: AISettingsSheets.AutoMode.sitesSubtitle,
                        keywords: "site card website access", revealedBy: "preferences.find.auto-mode"),
    SettingsSearchEntry(anchor: "preferences.find.auto-sign-ins", label: "Let auto mode allow sign-ins", tab: .dewAgent,
                        group: AIFeature.Group.dewAgent.rawValue,
                        subtitle: DewAgentSignInSettings.switchSubtitle,
                        keywords: "login sign in password touch id", revealedBy: "preferences.find.auto-mode"),
    SettingsSearchEntry(anchor: "preferences.find.coordinate-agents", label: "Coordinate without asking", tab: .dewAgent,
                        group: AIFeature.Group.dewAgent.rawValue, subtitle: "Dew checks each message first.",
                        keywords: "let dew agent coordinate your agents", revealedBy: "preferences.find.ai-\(AIFeature.agents.rawValue)"),
    // Browsing's one row: the six page features' sheet (each feature's own entry lands here while the sheet is closed).
    SettingsSearchEntry(anchor: "preferences.find.page-features", label: "Page features", tab: .dewAgent, group: "Browsing",
                        keywords: "reading organizing previews summaries translate rename tidy", revealedBy: "settings.ai"),
    SettingsSearchEntry(anchor: "preferences.find.never-translate", label: "Never offer to translate", tab: .dewAgent,
                        group: AIFeature.Group.reading.rawValue, keywords: "language", revealedBy: "settings.\(AIFeature.rewrite.settingKey)"),
    // Its switch's line names History's keys (the person's own), so the entry has none.
    SettingsSearchEntry(anchor: "preferences.find.hindsight", label: "Hindsight", tab: .hindsightHost, group: "History",
                        keywords: "history memory recall search page text mail chat banking health"),
    // In Hindsight's sheet (Manage on its row): while the sheet is closed the jump lands on Hindsight's row.
    SettingsSearchEntry(anchor: "preferences.find.hindsight-keep", label: "Keep pages for", tab: .hindsightHost, group: "Hindsight",
                        subtitle: "Picking a shorter time asks before deleting older text.", keywords: "history retention",
                        revealedBy: "preferences.find.hindsight"),
    SettingsSearchEntry(anchor: "preferences.find.hindsight-export", label: "Export as Markdown", tab: .hindsightHost, group: "Hindsight",
                        subtitle: "One file per page.", keywords: "notes obsidian",
                        revealedBy: "preferences.find.hindsight"),
    SettingsSearchEntry(anchor: "preferences.find.hindsight-skips", label: "Sites you skip", tab: .hindsightHost, group: "Hindsight",
                        keywords: "history private exclude", revealedBy: "preferences.find.hindsight"),
    SettingsSearchEntry(anchor: "preferences.find.dew-command", label: "Dew CLI", tab: .agentAccessHost, group: "Outside agents",
                        keywords: "command terminal install"),
    SettingsSearchEntry(anchor: "preferences.find.mcp-server", label: "MCP server for all agents", tab: .agentAccessHost, group: "Outside agents",
                        keywords: "claude codex cursor"),
    SettingsSearchEntry(anchor: "preferences.find.full-access", label: "Full access", tab: .agentAccessHost, group: "Outside agents",
                        subtitle: "Change settings, answer prompts, bypass warnings and read cookies.",
                        keywords: "agents permission confirmations certificate cookies manage"),
    SettingsSearchEntry(anchor: "preferences.find.agent-access", label: "Agent access", tab: .agentAccessHost, group: "Outside agents",
                        subtitle: "Choose which sites each agent can use.", revealedBy: "settings.command-line", opens: .agentAccess),
    SettingsSearchEntry(anchor: "preferences.find.apps-without-asking", label: appsWithoutAskingTitle, tab: .pagesAndLinks,
                        group: appsWithoutAskingGroup, keywords: "zoom slack app links external protocol always open"),
    SettingsSearchEntry(anchor: "preferences.waypoints", label: "Waypoints", tab: .pagesAndLinks, group: "Links from other apps",
                        subtitle: "Send matching links from other apps to the workspace you pick.", keywords: "rules open links in workspace other links current workspace junk drawer"),
    SettingsSearchEntry(anchor: "preferences.find.ad-blocker", label: "Ad blocker", tab: .websiteSettings(.settings), group: "Across all websites",
                        subtitle: "Turn it off for one site from its popup.", keywords: "ublock adblock trackers privacy"),
    // A sheet of the sites and each one's settings (zoom, permissions).
    SettingsSearchEntry(anchor: "preferences.find.site-settings", label: "Site settings", tab: .websiteSettings(.settings), group: "Each website",
                        subtitle: "Zoom, permissions and more.",
                        keywords: "permissions zoom location camera microphone notifications each website per site user agent load page as safari chrome edge mobile"),
    SettingsSearchEntry(anchor: "preferences.find.website-data", label: "Website data", tab: .websiteSettings(.settings), group: "Each website",
                        subtitle: "Cookies and storage kept on this Mac.", keywords: "cookies storage clear cache",
                        opens: .websiteSettings(.manageWebsiteData)),
    SettingsSearchEntry(anchor: "preferences.find.password-manager", label: "Password manager", tab: .passwordManager,
                        keywords: "1password bitwarden keychain autofill"),
    SettingsSearchEntry(anchor: "preferences.find.fill-cards-addresses", label: "Fill cards and addresses with Dew", tab: .passwordManager,
                        keywords: "autofill credit card payment address shipping 1password bitwarden"),
    SettingsSearchEntry(anchor: "preferences.find.sign-in", label: "Sign in to Dew", tab: .account,
                        subtitle: "Sync your workspaces and pages across your Macs, and use Dew Agent. Your pages on this Mac stay as they are.",
                        keywords: "login account"),
    SettingsSearchEntry(anchor: "preferences.find.restore-version", label: "Restore a previous version", tab: .account,
                        subtitle: "Your sidebar and Shelves, up to 7 days back.", keywords: "version history undo backup rewind"),
    // Plan & usage: only while billing is on for the account (`shownNow`).
    // Buy credits and Auto top-up open from the lead card's Buy credits (their sheet), at the page's top.
    SettingsSearchEntry(anchor: "preferences.find.buy-credits", label: "Buy credits", tab: .planAndUsage,
                        subtitle: "They never expire.", keywords: "ai credits top up pay purchase"),
    SettingsSearchEntry(anchor: "preferences.find.auto-top-up", label: "Auto top-up", tab: .planAndUsage,
                        keywords: "ai credits automatic refill"),
    SettingsSearchEntry(anchor: "preferences.find.manage-billing", label: "Manage billing", tab: .planAndUsage, group: "Billing",
                        subtitle: "Card, invoices and tax id.", keywords: "subscription payment receipt invoice cancel plan"),
    SettingsSearchEntry(anchor: "preferences.find.reset-account", label: "Reset account", tab: .account,
                        subtitle: "Clears synced data. Your Macs keep theirs.", keywords: "sync server wipe start over"),
    SettingsSearchEntry(anchor: "preferences.find.delete-account", label: "Delete account", tab: .account,
                        subtitle: "Your data on this Mac stays."),
  ]

  /// The `preferences.find.<id>` part for a row titled `title` (the rows with no setting key, so no `settings.<key>`
  /// anchor): rows tag themselves by their title (`ViewAnchors.settingAnchor(forRowTitle:)`).
  public static func rowAnchor(forTitle title: String) -> String? {
    rowAnchors[title]
  }

  private static let rowAnchors: [String: String] = {
    var byTitle: [String: String] = [:]
    for row in rows where row.anchor.hasPrefix("preferences.find.") { byTitle[row.label] = String(row.anchor.dropFirst("preferences.find.".count)) }
    for feature in AIFeature.allCases where !feature.syncs { byTitle[feature.title] = "ai-\(feature.rawValue)" }
    return byTitle
  }()

  /// Rows in the Settings sources that aren't searched, and why: a state rather than a setting, or a part of a row that is.
  /// A title with an interpolation counts by its fixed start ("Also keep ").
  public static let unsearched: Set<String> = [
    // A state, not a setting.
    "Dew Agent isn't available in this build.", "Website settings aren't in this build.", "The password manager isn't in this build.",
    "Your account isn't available in this build.", "No tweaks yet.", "Saved ", "Outside agent access", "Agent setup unavailable", "Looking for agents", "No agents found",
    "Dew isn't your default browser", "Paused", "Saved pages", "Can't reach its key", "Locked pages", "Daily allowance", "Sign in to use AI",
    // Plan & usage's states and the parts of rows that are searched (the credits meter, auto top-up's limits, Change plan's
    // sheet, Buy credits' sheet and its custom amount, the usage while it loads or after it failed).
    "AI credits", "Credits", "When under", "Buy each time", "Up to", "Billed", "Usage by day", "Couldn't load your usage",
    "Couldn't load your plan", "Couldn't load the plans", "Plans", "Custom amount", "Couldn't load your credits",
    // Part of a row or page that is searched (Hindsight's kinds, Site Search's and Waypoints' own pages, the Sync card,
    // Auto mode's sheet, whose row is searched).
    "Keep mail", "Keep chat", "Keep banking", "Keep health", "Add", "Find", "Each website", "Other links open in", "Sync",
    "Steps you asked for in the chat", "Payments, sign-ups and closing an account", "Your files, commands and agents",
    // Part of the searchable Password manager group. Only Dew Keychain shows this row, and only while Touch ID
    // is unavailable. Closing or opening the lid can remove the target while Settings is open.
    "Ask for your Mac password",
    // Inside a sheet, not a Settings row: the version list's spinner while it loads (AppKit's rows need a title).
    "",
  ]

  /// What shows a feature's switch: Ask Dew for the ones nested under it (they show while it's on), Page features for the
  /// six in its sheet, AI for Ask Dew.
  static func revealer(of feature: AIFeature) -> String {
    if let parent = feature.requires { return "settings.\(parent.settingKey)" }
    return feature.group == .dewAgent ? "settings.ai" : "preferences.find.page-features"
  }

  /// Every entry, tabs and rows, in tab order then page order: the order ties are broken in.
  public static func entries(available: (PreferencesCategory) -> Bool = { _ in true }) -> [SettingsSearchEntry] {
    var byTab: [PreferencesCategory: [SettingsSearchEntry]] = [:]
    for setting in DewSettings.all {
      guard UIAnchors.settingsWithoutAnchor[setting.key] == nil, let place = UIAnchors.place(for: setting), let tab = place.category else { continue }
      let extra = extras[setting.key] ?? Extra()
      var revealedBy = extra.revealedBy
      var group = extra.group
      var subtitle = extra.subtitle
      if let feature = AIFeature.synced.first(where: { $0.settingKey == setting.key }) {
        group = feature.group.rawValue
        subtitle = feature.subtitle
        revealedBy = revealer(of: feature)
      }
      let entry = SettingsSearchEntry(anchor: "settings.\(setting.key)", label: place.label, tab: tab, group: group, subtitle: subtitle,
                                      keywords: [extra.keywords, setting.keywords].filter { !$0.isEmpty }.joined(separator: " "),
                                      settingKey: setting.key, revealedBy: revealedBy)
      byTab[tab.searchTab, default: []].append(entry)
    }
    for feature in AIFeature.allCases where !feature.syncs {
      byTab[.dewAgent, default: []].append(SettingsSearchEntry(anchor: "preferences.find.ai-\(feature.rawValue)", label: feature.title, tab: .dewAgent,
                                                            group: feature.group.rawValue, subtitle: feature.subtitle,
                                                            keywords: feature == .files ? "folders documents" : "your agents claude codex sessions",
                                                            revealedBy: revealer(of: feature)))
    }
    for row in rows { byTab[row.tab.searchTab, default: []].append(row) }
    var out: [SettingsSearchEntry] = []
    for tab in PreferencesCategory.allCases where available(tab) {
      out.append(SettingsSearchEntry(anchor: "preferences.category.\(tab.name)", label: tab.name, tab: tab))
      out += byTab[tab.searchTab] ?? []
    }
    return out
  }

  /// Whether the page shows `entry`'s row now, for a row only some states show: Sign in to Dew while signed out, Reset
  /// account, Delete account and Restore a previous version while signed in.
  /// The rest always show (or show their switch).
  public static func shownNow(_ entry: SettingsSearchEntry, env: CommandEnvironment) -> Bool {
    let signedIn = env.backend.map { $0.account.isSignedIn && $0.account.profile != nil } ?? false
    switch entry.anchor {
    case "preferences.find.sign-in": return !signedIn
    case "preferences.find.reset-account", "preferences.find.delete-account", "preferences.find.restore-version": return signedIn
    case "preferences.find.reset-buttons": return !env.context.buttonLayout.placesAreStandard
    case "preferences.find.reset-icons": return !env.context.buttonLayout.icons.isEmpty
    case "preferences.find.buy-credits", "preferences.find.auto-top-up", "preferences.find.manage-billing":
      return env.backend.map { DewExtras.core?.billingIsOn($0) == true } ?? false
    default:
      // Not a switch this account doesn't have, nor a row only it reveals (`DewSettings.isHidden`).
      let revealer = entry.revealedBy.flatMap { $0.hasPrefix("settings.") ? String($0.dropFirst("settings.".count)) : nil }
      return ![entry.settingKey, revealer].contains { $0.map { DewSettings.isHidden($0, env: env) } == true }
    }
  }

  /// What a jump to `entry` lands on: the row, or while a switch that's off hides it, that switch (again while that one is
  /// hidden too: Translate into, then Rewrite, then AI), which can be on another tab (Keep locked pages on top's switch is
  /// in Advanced). Followed by the switches between, for `SettingsJump.target` to fall back on while a page lays out.
  public static func landing(_ entry: SettingsSearchEntry, in all: [SettingsSearchEntry], env: CommandEnvironment) -> [SettingsSearchEntry] {
    var chain = [entry]
    var seen: Set<String> = [entry.anchor]
    while let by = chain.last?.revealedBy, !seen.contains(by), let next = all.first(where: { $0.anchor == by }) {
      chain.append(next)
      seen.insert(by)
    }
    if ["preferences.find.dew-command", "preferences.find.mcp-server"].contains(entry.anchor),
       let summary = all.first(where: { $0.anchor == "settings.command-line" }) {
      // The command loads asynchronously and MCP is absent without a shell agent.
      return [entry, summary]
    }
    // The first one a switch doesn't hide now: a bool setting that's off hides what it reveals; any other (a choice, a
    // row with no setting) is taken as showing it, and the jump falls back along the chain on the page.
    func hidden(_ e: SettingsSearchEntry) -> Bool {
      guard let by = e.revealedBy, by.hasPrefix("settings."), let setting = DewSettings.setting(String(by.dropFirst("settings.".count))),
            case .bool = setting.kind else { return false }
      return setting.get(env) != "true"
    }
    let start = chain.firstIndex { !hidden($0) } ?? chain.count - 1
    let landing = chain[start]
    return chain[start...].filter { $0.tab.isSameTab(as: landing.tab) }
  }

  // MARK: - Matching

  /// Lower case, accents folded, split on anything that isn't a letter or a digit. No stop words and no shortest
  /// length: "the" is on the way to Theme and "an" to Animations.
  nonisolated public static func words(_ text: String) -> [String] {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      .split { !$0.isLetter && !$0.isNumber }
      .map(String.init)
  }

  /// How well one typed word matches an entry: the label's first word starts with it (5), another label word (4), a
  /// keyword (3), the group or tab (2), the subtitle (1); 0, no match.
  nonisolated static func score(_ term: String, _ entry: SettingsSearchEntry, typo: Bool) -> Int {
    func hit(_ list: [String]) -> Bool {
      list.contains { $0.hasPrefix(term) } || (typo && term.count >= 5 && list.contains { withinOneEdit($0.prefix(term.count + 1), term) || withinOneEdit($0, term) })
    }
    let label = words(entry.label)
    if let first = label.first, first.hasPrefix(term) || (typo && term.count >= 5 && withinOneEdit(first, term)) { return 5 }
    if hit(label) { return 4 }
    if hit(words(entry.keywords)) { return 3 }
    if hit(words([entry.group, entry.tab.name].compactMap { $0 }.joined(separator: " "))) { return 2 }
    if hit(words(entry.subtitle)) { return 1 }
    return 0
  }

  /// The entries every typed word matches, best first; ties keep `entries`' order (tab, then page). With no match, the
  /// same again allowing one typo in a word of 5 letters or more.
  nonisolated public static func search(_ text: String, in entries: [SettingsSearchEntry]) -> [SettingsSearchEntry] {
    let terms = words(text)
    guard !terms.isEmpty else { return [] }
    func ranked(typo: Bool) -> [SettingsSearchEntry] {
      entries.enumerated().compactMap { index, entry -> (Int, Int, SettingsSearchEntry)? in
        var total = 0
        for term in terms {
          let s = score(term, entry, typo: typo)
          if s == 0 { return nil }
          total += s
        }
        // The whole text at the start of the label beats the same words scattered ("page pre" → Page previews).
        if entry.label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(terms.joined(separator: " ")) { total += 2 }
        return (total, index, entry)
      }
      .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
      .map(\.2)
    }
    let exact = ranked(typo: false)
    return exact.isEmpty ? ranked(typo: true) : exact
  }

  /// The parts of `label` to bold for `text`: each word's start that a typed word begins (folded the same way).
  nonisolated public static func matchedRanges(in label: String, for text: String) -> [Range<String.Index>] {
    let terms = words(text)
    guard !terms.isEmpty else { return [] }
    var ranges: [Range<String.Index>] = []
    var i = label.startIndex
    while i < label.endIndex {
      guard label[i].isLetter || label[i].isNumber else { i = label.index(after: i); continue }
      var end = i
      while end < label.endIndex, label[end].isLetter || label[end].isNumber { end = label.index(after: end) }
      let word = String(label[i..<end]).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
      if let term = terms.filter({ word.hasPrefix($0) }).max(by: { $0.count < $1.count }) {
        ranges.append(i..<label.index(i, offsetBy: min(term.count, label.distance(from: i, to: end))))
      }
      i = end
    }
    return ranges
  }

  /// What a result shows on its right to change the setting there, read and written through `dew settings`' own
  /// functions (`DewSettings.set`), as the page's row is: a switch for an on/off setting, a menu with the page's names for
  /// two choices. Only settings Help may put on a card (`DewSettings.helpAccess`); the person's own (AI, Allow agents,
  /// cookies…) keep their page row's checks, and Hindsight's rows ask or delete, so those lead to their row instead.
  static let notPlainSwitches: Set<String> = ["address-bar-in-sidebar", "hardware-video-on-youtube", "pinned-pages-first"]

  public enum LiveControl {
    case toggle(DewSetting)
    case menu(DewSetting, choices: [(value: String, title: String)])
  }

  public static func liveControl(_ entry: SettingsSearchEntry) -> LiveControl? {
    // A row shown only while another is on leads there first; then only a card setting can be changed here.
    guard entry.revealedBy == nil, let key = entry.settingKey, DewSettings.helpAccess(key) == .card,
          let setting = DewSettings.setting(key) else { return nil }
    switch setting.kind {
    case .bool:
      // Only where the page's row is a plain switch on that value: not Hardware video on YouTube (off on a Mac that plays
      // AV1 in hardware) or Keep locked pages on top (asks first).
      return notPlainSwitches.contains(key) ? nil : .toggle(setting)
    case .choice:
      // The names the page shows, from the same types its menu reads.
      switch key {
      case "shortcut-mapping": return .menu(setting, choices: ShortcutMappingMode.allCases.map { ($0.name, $0.title) })
      case "shortcut-conflicts":
        return .menu(setting, choices: DewSettings.conflictNames.map { ($0.0, $0.1.text) })
      // High refresh rate's menu may ask to restart, and the app icon's row is pictures: their rows.
      default: return nil
      }
    case .text, .list: return nil
    }
  }

  /// One letter added, removed, swapped or changed ("animatoins" → "animations").
  nonisolated static func withinOneEdit<S: StringProtocol>(_ a: S, _ b: String) -> Bool {
    let x = Array(a), y = Array(b)
    if abs(x.count - y.count) > 1 { return false }
    var i = 0
    while i < min(x.count, y.count), x[i] == y[i] { i += 1 }
    if i == min(x.count, y.count) { return true }
    if x.count == y.count {
      if Array(x[(i + 1)...]) == Array(y[(i + 1)...]) { return true }
      return i + 1 < x.count && x[i] == y[i + 1] && x[i + 1] == y[i] && Array(x[(i + 2)...]) == Array(y[(i + 2)...])
    }
    return x.count > y.count ? Array(x[(i + 1)...]) == Array(y[i...]) : Array(x[i...]) == Array(y[(i + 1)...])
  }
}

extension PreferencesCategory {
  /// The tab a sub-page's rows list under (Site Search's under General).
  var searchTab: PreferencesCategory {
    switch self {
    case .siteSearch: return .general
    case .websiteSettings: return .websiteSettings(.settings)
    case .agentAccess: return Self.agentAccessHost
    default: return self
    }
  }
}
