import Foundation

/// Every setting `dew settings` reads and changes, by a stable kebab-case key. Changes go through the same paths as the
/// Settings window (`CommandContext.setBoolPreference`, `colorScheme`, `CommandEnvironment.setMappingMode`, the command
/// settings store), so their side effects (engine preferences, palettes, the shortcut mapping) happen as they do there.
@MainActor
public struct DewSetting {
  public enum Kind: Equatable, Sendable {
    case bool
    case choice([String])
    case text
    /// The person's own named items, each with a value (Site Search's keywords and their addresses): read whole, changed
    /// one item at a time (`DewSetting.list`, `DewSettings.setItem`).
    case list
  }

  public let key: String
  /// The Settings window's section.
  public let section: String
  public let title: String
  public let kind: Kind
  public let get: @MainActor (CommandEnvironment) -> String
  /// Takes a value already checked against `kind` (`DewSettings.set`).
  public let set: @MainActor (CommandEnvironment, String) throws -> Void
  /// The switch behind it, for a preference switch (whether live sync carries it: `DewSettings.syncs`).
  public var preference: AppPreference?
  /// Kept in `CommandSettings` (the keyboard and search settings), which live sync carries but for the override key.
  public var inCommandSettings = false
  /// A text setting's own check (`DewSettings.check`): the value as kept, or why not. Without it, any text but none.
  public var clean: (@Sendable (String) throws -> String)?
  /// Words it's asked for by that its title and section don't say, as `CommandRow.keywords`: Help's search
  /// (`HelpCatalog`) weighs them below the title.
  public var keywords: String
  /// A choice's other spellings, lowercased, and the choice each stands for (`DewSettings.check`): a name the choice had
  /// before, which people, Dew Agent and scripts may still use. Never listed or shown; the value set is the choice's own.
  public var choiceAliases: [String: String] = [:]
  /// A list setting's items and how one changes (`Kind.list`).
  public var list: DewSettingList?
  /// A text setting's values a problem report may name, each by its own fixed word (`ReportSettings`): only an exact
  /// match, and only Dew's own values, never anything the person typed or chose a folder for. Any other text is "set".
  public var reportWords: [String: String] = [:]

  init(_ key: String, section: String, title: String, kind: Kind, keywords: String = "",
       get: @escaping @MainActor (CommandEnvironment) -> String, set: @escaping @MainActor (CommandEnvironment, String) throws -> Void) {
    self.key = key; self.section = section; self.title = title; self.kind = kind; self.keywords = keywords
    self.get = get; self.set = set
  }

  static func bool(_ key: String, section: String, title: String, _ preference: AppPreference, inverted: Bool = false,
                   keywords: String = "") -> DewSetting {
    var setting = DewSetting(key, section: section, title: title, kind: .bool, keywords: keywords,
                             get: { String($0.context.boolPreference(preference) != inverted) },
                             set: { env, value in env.context.setBoolPreference(preference, (value == "true") != inverted) })
    setting.preference = preference
    return setting
  }

  static func command(_ key: String, section: String, title: String, _ path: WritableKeyPath<CommandSettings, Bool>,
                      inverted: Bool = false) -> DewSetting {
    var setting = DewSetting(key, section: section, title: title, kind: .bool,
                             get: { String($0.settings.settings[keyPath: path] != inverted) },
                             set: { env, value in env.settings.settings[keyPath: path] = (value == "true") != inverted })
    setting.inCommandSettings = true
    return setting
  }
}

/// A list setting's items (`DewSetting.Kind.list`): the person's own, by name, each with a value, changed one at a time
/// through the same path as the setting's own page in Settings, so its checks, storage and notifications are the page's.
@MainActor
public struct DewSettingList {
  /// What one item is called ("keyword"), and more than one.
  public let one: String
  public let many: String
  /// The Settings page the list is on (Help's Show me where opens it).
  public let page: PreferencesCategory
  /// The person's items as the page lists them.
  public let items: @MainActor (CommandEnvironment) -> [(name: String, value: String)]
  /// An item's name and value as they'd be kept, or why not (`DewSettingError.invalidItem`, in the page's own words).
  /// An empty value (removing it) checks only the name.
  public let check: @Sendable (_ name: String, _ value: String) throws -> (name: String, value: String)
  /// Adds the item or changes its value (both as `check` gave them); an empty value removes it.
  public let set: @MainActor (CommandEnvironment, _ name: String, _ value: String) -> Void
  /// Dew's own item of that name, which one of the person's replaces and which stays when theirs goes: its words
  /// ("YouTube"), nil when there's none.
  public let builtIn: @Sendable (_ name: String) -> String?
  /// Whether `value` for `name` is what Dew's own item already does, so one of the person's would change nothing.
  public let isBuiltIn: @Sendable (_ name: String, _ value: String) -> Bool
  /// A list of Dew's own items the person turns off (`site-search-built-in`): an item with no value is on, and reads as
  /// this word ("on"); the list's items are the ones turned off. Nil for a list of the person's own items.
  public var noValue: String? = nil
}

public enum DewSettingError: Error, Equatable, CustomStringConvertible {
  case unknownKey(String)
  case invalidValue(key: String, value: String, expected: String)
  /// Can't change now (`reason` says why and what to do).
  case unavailable(key: String, reason: String)
  /// A list setting's item can't be kept: `reason` in its Settings page's words.
  case invalidItem(key: String, item: String, reason: String)

  public var description: String {
    switch self {
    case .unknownKey(let key): return "no setting \"\(key)\" (dew settings lists them)"
    case .invalidValue(let key, let value, let expected): return "\(key) can't be \"\(value)\": expected \(expected)"
    case .unavailable(let key, let reason): return "\(key) can't change now: \(reason)"
    case .invalidItem(let key, let item, let reason): return "\(key) \"\(item)\": \(reason)"
    }
  }
}

@MainActor
public enum DewSettings {
  /// The "If shortcuts conflict…" choices, by the name `dew` shows (and live sync's `commandsettings` record).
  nonisolated static let conflictNames: [(String, ShortcutModePreference)] = [
    ("dew", .preferDew), ("dew-except-focus", .preferWebsiteInFocusMode), ("website", .preferWebsite),
  ]

  /// The "Preview in the mini-window first" choices (`LinkPreviewMode`), by the picker's words: Always, Links without a
  /// rule, Never.
  nonisolated static let linkPreviewNames: [(String, LinkPreviewMode)] = [
    ("always", .always), ("without-rule", .withoutRule), ("never", .never),
  ]

  public static let all: [DewSetting] = [
    // General
    // Without it, "dark mode" finds only Change color scheme, a command the person runs, so Dew Agent tells them to run it
    // instead of offering this on a card.
    DewSetting("theme", section: "Appearance", title: "Theme", kind: .choice(ColorSchemeSetting.allCases.map(\.rawValue)),
               keywords: "dark mode light night appearance colours colors",
               get: { $0.context.colorScheme.rawValue },
               set: { env, value in
                 try refuseInIncognito("theme", env)
                 env.context.colorScheme = ColorSchemeSetting(rawValue: value) ?? .magic
               }),
    themeColors,
    .bool("animations", section: "Appearance", title: "Allow animations", .enableAnimations),
    .bool("always-show-top-bar", section: "Appearance", title: "Always show top bar", .enableAutoHideTopbar, inverted: true),
    // App-wide and this Mac's only: not synced (`syncs`), each window keeping its own width and shown or hidden.
    DewSetting("sidebar-position", section: "Appearance", title: "Sidebar position",
               kind: .choice(SidebarPlacement.allCases.map(\.rawValue)),
               keywords: "sidebar side bar left right move page list tabs vertical position layout",
               get: { $0.context.sidebarPlacement.rawValue },
               set: { env, value in env.context.sidebarPlacement = SidebarPlacement(rawValue: value) ?? .left }),
    .bool("address-bar-in-sidebar", section: "Appearance", title: "Address bar", .addressBarInSidebar,
          keywords: "move url bar address website search location sidebar left right side tabs"),
    // This Mac's only, as the sidebar's side and text size: screens differ.
    DewSetting("sidebar-spacing", section: "Appearance", title: "Sidebar spacing",
               kind: .choice(SidebarSpacing.allCases.map(\.rawValue)),
               keywords: "sidebar page row spacing compact spacious density height vertical tabs",
               get: { $0.context.sidebarSpacing.rawValue },
               set: { env, value in env.context.sidebarSpacing = SidebarSpacing(rawValue: value) ?? .default }),
    favoriteRows,
    // This Mac's only, as the sidebar's side (`syncs`: no preference behind it): screens differ.
    DewSetting("text-size", section: "Appearance", title: "Text size", kind: .choice(TextSize.allCases.map(\.rawValue)),
               keywords: "font text size bigger smaller larger zoom readable accessibility",
               get: { $0.context.textSize.rawValue },
               set: { env, value in env.context.textSize = TextSize(rawValue: value) ?? .default }),
    appIcon,
    .bool("url-in-title-bar", section: "Appearance", title: "Show the URL in the title bar", .showUrlInTitleBar),
    .bool("reduce-hints", section: "General", title: "Reduce informational hints", .reduceHints),
    .bool("tips", section: "General", title: "Tips", .enableNudges),
    .bool("page-previews", section: "Pages & Links", title: "Page previews", .pagePreviews),
    // "Dew is here" on Dew's windows in Mission Control (`MissionControlOverlays`). This Mac's only
    // (`LiveSyncRecords.perMacSwitches`), as its Mission Control is. Its row's title, word for word (Settings ›
    // Appearance › Window).
    .bool("mission-control-labels", section: "Appearance", title: "Label windows in Mission Control", .missionControlOverlay,
          keywords: "mission control expose exposé windows overview find spot overlay dew is here grouped group"),
    .bool("suggestions", section: "General", title: "Suggestions", .suggestions),
    .bool("usage-stats", section: "General", title: "Share usage stats", .shareUsageStats, keywords: "analytics telemetry tracking privacy posthog"),
    nightlyUpdates,
    .bool("pinned-pages-first", section: "Advanced", title: "Keep pinned pages first (with Classic sidebar on)", .orderedPinnedTabList),
    downloadsFolder,
    DewSetting("notifications", section: "Websites", title: "Notifications from webpages",
               kind: .choice(WebNotificationSetting.allCases.map(\.rawValue)),
               get: { $0.context.notificationSetting.rawValue },
               set: { env, value in env.context.notificationSetting = WebNotificationSetting(rawValue: value) ?? .all }),
    // Websites
    // Without it, "Show a link's address when I hover" finds only its command, which the person runs.
    .bool("preview-links", section: "Pages & Links", title: "Preview URL on hover", .showLinksOnHover,
          keywords: "address status bar pointing"),
    // Here so Dew Agent's Help can find and change it.
    DewSetting("new-page-position", section: "Pages & Links", title: "Open new pages at",
               kind: .choice(NewPagePosition.allCases.map(\.rawValue)),
               keywords: "new page tab open position top bottom start end order list sidebar",
               get: { $0.context.newPagePosition.rawValue },
               set: { env, value in
                 try refuseInIncognito("new-page-position", env)
                 env.context.newPagePosition = NewPagePosition(rawValue: value) ?? .top
               }),
    DewSetting("workspace-switch-landing", section: "Pages & Links", title: "When switching workspaces",
               kind: .choice(WorkspaceSwitchLanding.allCases.map(\.rawValue)),
               keywords: "workspace switch swipe change landing new page tab last visited",
               get: { $0.context.workspaceSwitchLanding.rawValue },
               set: { env, value in
                 env.context.workspaceSwitchLanding = WorkspaceSwitchLanding(rawValue: value) ?? .lastVisited
               }),
    .bool("fit-wide-pages", section: "Pages & Links", title: "Fit pages that are slightly too wide", .automaticPageWidthFit,
          keywords: "zoom shrink narrow window width sideways horizontal scroll wide"),
    .bool("auto-picture-in-picture", section: "Pages & Links", title: "Automatic Picture in Picture", .automaticPictureInPicture,
          keywords: "pip float floating video mini player leave switch tab page"),
    .bool("remember-side-page-per-workspace", section: "Pages & Links", title: "Remember Side Page per workspace", .rememberSidePagePerWorkspace,
          keywords: "side page split screen workspace switch remember collapse close hide reopen"),
    .bool("third-party-cookies", section: "Websites", title: "Third-party cookies", .allowThirdPartyCookies),
    .bool("sign-in-prompts", section: "Websites", title: "Sign-in prompts", .allowSignInPrompts,
          keywords: "fedcm one tap google sign in with"),
    .bool("peek-favorite-links", section: "Pages & Links", title: "Peek links from favorites", .peekFavoriteLinks),
    .bool("peek-pinned-page-links", section: "Pages & Links", title: "Peek links from pinned pages", .peekPinnedPageLinks),
    .bool("local-projects", section: "Pages & Links", title: "Show the project behind local pages", .localProjects,
          keywords: "localhost dev server folder project port"),
    .bool("local-projects-keep-servers", section: "Pages & Links", title: "Keep dev servers running when Dew quits",
          .localProjectsKeepServers, keywords: "localhost dev server npm run dev start stop quit"),
    // Pages & Links
    // Here so Dew Agent's Help can change it, not guess Set waypoints… and say it can't change the preview.
    DewSetting("link-preview", section: "Pages & Links", title: "Preview in the mini-window first",
               kind: .choice(linkPreviewNames.map(\.0)),
               keywords: "links from other apps mini-window miniwindow preview open straight directly skip external",
               get: { env in linkPreviewNames.first { $0.1 == env.context.linkPreviewMode }?.0 ?? "always" },
               set: { env, value in env.context.linkPreviewMode = linkPreviewNames.first { $0.0 == value }?.1 ?? .always }),
    // Search
    DewSetting("search-engine", section: "General", title: "Search engine (a name, or a URL with %s)",
               kind: .text,
               get: { $0.settings.settings.preferredSearchEngine.rawValue },
               set: { env, value in env.settings.settings.preferredSearchEngine = try searchEngine(from: value) }),
    siteSearch,
    builtInSiteSearch,
    DewSetting("translation-language", section: "AI", title: "Translate pages to (a language name, like French)", kind: .text,
               get: { $0.context.preferredLanguage },
               set: { env, value in
                 guard let language = TranslationLanguage.all.first(where: { $0.name.caseInsensitiveCompare(value) == .orderedSame }) else {
                   throw DewSettingError.invalidValue(key: "translation-language", value: value, expected: "a language name, like French or English (US)")
                 }
                 env.context.preferredLanguage = language.name
               }),
    // Shortcuts
    shortcutMapping,
    .command("single-key-shortcuts", section: "Shortcuts", title: "Single-key shortcuts (Classic mapping)", \.enableSingleKeyShortcuts),
    DewSetting("shortcut-conflicts", section: "Shortcuts", title: "If shortcuts conflict, prefer", kind: .choice(conflictNames.map(\.0)),
               get: { env in conflictNames.first { $0.1 == env.settings.settings.shortcutPreference }?.0 ?? "dew-except-focus" },
               set: { env, value in
                 env.setShortcutPreference(conflictNames.first { $0.0 == value }?.1 ?? .preferWebsiteInFocusMode)
               }),
    DewSetting("override-modifier", section: "Shortcuts", title: "Hold to give Dew the keys",
               kind: .choice(OverrideModifier.allCases.map(\.rawValue)),
               get: { $0.settings.settings.overrideModifier.rawValue },
               set: { env, value in env.settings.settings.overrideModifier = OverrideModifier(rawValue: value) ?? .function }),
    .command("search-from-any-app", section: "Shortcuts", title: "Search from anywhere", \.searchFromAnyApp),
    // Titles and sections as Settings names them: a card shows them.
    .command("same-key-for-focus-mode", section: "Shortcuts", title: "One shortcut enters and leaves Focus mode",
             \.mergeEnterAndExitFocusMode),
    .command("quit-protection", section: "General", title: "Ask before quitting", \.blockAccidentalQuitProtection, inverted: true),
    // Its switch is in the shortcuts cheat sheet, not Settings: "Shortcuts ›" read as Settings' tab.
    .command("expert-mode", section: "Cheat sheet", title: "Expert Mode", \.expertMode),
    .command("blur-behind-search", section: "General", title: "Blur behind Lazy Search", \.allowBlurBehindModals),
    // Advanced
    .bool("unload-unused-pages", section: "Advanced", title: "Unload unused pages", .enableAutomaticPageSuspension),
    unloadAfter,
    askBeforeKeepLoaded,
    .bool("fade-unloaded-icons", section: "Advanced", title: "Fade icons of unloaded pages", .onlyColorLoadedTabIcons),
    highRefreshRate,
    .bool("hardware-video-on-youtube", section: "Advanced", title: "Hardware video on YouTube", .preferHardwareVideoOnYouTube),
    .bool("preload-top-sites", section: "General", title: "Preload top sites while typing", .preloadTopSites),
    .bool("classic-sidebar", section: "Advanced", title: "Classic sidebar (off: the workspace row and the pinned section)", .classicSidebar),
    .bool("per-page-profiles", section: "Advanced", title: "Per-page profiles (a page's menu sets its own profile)", .perPageProfiles),
    .bool("stoplight-island", section: "Advanced", title: "Stoplight island", .stoplightIsland,
          keywords: "labs stoplights traffic lights window controls close minimize zoom notch corner hover right sidebar"),
    .bool("play-protected-video-with-webkit", section: "Advanced", title: "Play protected video with WebKit (the DRM list's sites open in WebKit)",
          .playProtectedVideoWithWebKit),
    .bool("developer-mode", section: "Advanced", title: "Developer mode (the Developer menu; only where Settings shows it)", .developerMode),
    // Placed as the build shows it (`agentAccessHost`): on AI, or on Advanced without AI.
    .bool("command-line", section: PreferencesCategory.agentAccessHost.name, title: AgentSwitchText.title, .allowCommandLineControl),
    .bool("continue-agents", section: "AI", title: "Continue agents after restarts", .continueAgentsAfterRestarts),
    .bool("auto-collapse-ask-dew", section: "AI", title: "Auto-collapse Ask Dew", .autoCollapseAskDew,
          keywords: "close hide collapse sidebar agent panel switch page tab new page workspace"),
    tidyInstructions,
  ] + aiSwitches

  /// Settings › General › Basics › "Nightly updates" (`NightlyUpdates`): the beta feed instead of the stable one. Only
  /// in a copy that carries a beta feed (`CommandContext.nightlyUpdatesDefaults`; hidden elsewhere: `isHidden`). Set as
  /// the Settings row sets it (`NightlyUpdates.set`): the person's own choice, so the server's channel stops moving this
  /// Mac, and `didChange` tells the updater and an open Settings page. Here so Dew Agent can change the update channel
  /// when asked.
  static var nightlyUpdates: DewSetting {
    DewSetting("nightly-updates", section: "General", title: "Nightly updates", kind: .bool,
               keywords: "channel nightly beta stable early earlier sooner ahead",
               get: { env in env.context.nightlyUpdatesDefaults.map { String(NightlyUpdates.isOn(defaults: $0)) } ?? "false" },
               set: { env, value in
                 guard let defaults = env.context.nightlyUpdatesDefaults else {
                   throw DewSettingError.unavailable(key: "nightly-updates", reason: nightlyUnavailable)
                 }
                 NightlyUpdates.set(value == "true", defaults: defaults)
               })
  }

  /// "Save downloads to": a folder, or "ask". A report names "ask" and never the folder.
  static var downloadsFolder: DewSetting {
    var setting = DewSetting("downloads-folder", section: "General", title: "Save downloads to (a folder, or \"ask\")", kind: .text,
                             get: { $0.context.downloadsFolder?.path ?? "ask" },
                             set: { env, value in
                               if value == "ask" { env.context.downloadsFolder = nil; return }
                               let path = (value as NSString).expandingTildeInPath
                               var isDirectory: ObjCBool = false
                               guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                                     isDirectory.boolValue else {
                                 throw DewSettingError.invalidValue(key: "downloads-folder", value: value, expected: "a folder that exists, or \"ask\"")
                               }
                               env.context.downloadsFolder = URL(fileURLWithPath: path, isDirectory: true)
                             })
    setting.reportWords = ["ask": "ask"]
    return setting
  }

  /// The Custom theme's colors as JSON (`CustomTheme`): {"dots":[{"hue":40,"chroma":0.8}],"intensity":0.5,"grain":0,
  /// "appearance":"auto"}. Only the colors: Theme is its own setting (`theme`, custom to show them). Deliberately never
  /// switches Theme to Personal, so a card or Undo that sets Theme back doesn't end on Personal again; a Help card adds
  /// Theme itself (`helpCardChanges`). Checked and kept as the theme writes itself (sorted keys, clamped), so a
  /// card is never offered for JSON that can't be set, and compares as the setting does. A card shows it in words
  /// (`HelpSettingChange.word(_:key:)`); Dew Agent gets the JSON.
  static var themeColors: DewSetting {
    var setting = DewSetting("theme-colors", section: "Appearance", title: "Personal theme colors", kind: .text,
                             keywords: "custom personal colour color hue accent gradient tint",
                             get: { $0.context.customTheme.json },
                             set: { env, value in
                               guard let theme = try? JSONDecoder().decode(CustomTheme.self, from: Data(value.utf8)) else {
                                 throw DewSettingError.invalidValue(key: "theme-colors", value: value, expected: themeColorsExpected)
                               }
                               try refuseInIncognito("theme-colors", env)
                               env.context.customTheme = theme
                             })
    setting.clean = { value in
      guard let theme = try? JSONDecoder().decode(CustomTheme.self, from: Data(value.utf8)) else {
        throw DewSettingError.invalidValue(key: "theme-colors", value: value, expected: themeColorsExpected)
      }
      return theme.json
    }
    setting.reportWords = [CustomTheme.default.json: "default"]
    return setting
  }

  nonisolated static let themeColorsExpected = "the theme as JSON, as `dew settings get theme-colors` prints it"

  /// Settings › General › Look › "App icon" (`AppIconChoice`): Dew's icon in the Dock, this Mac's own (not synced), put
  /// on the Dock at once as its card's click does (`CommandContext.appIcon`, the app's `AppIconController`). Its id or its
  /// name ("Luna").
  static var appIcon: DewSetting {
    DewSetting("app-icon", section: "Appearance", title: "App icon", kind: .choice(AppIconChoice.allCases.map(\.rawValue)),
               keywords: "dock icon logo luna nebula neptune mars moon sun",
               get: { $0.context.appIcon.rawValue },
               set: { env, value in env.context.appIcon = AppIconChoice(rawValue: value) ?? .dew })
  }

  /// Settings › Advanced › "High refresh rate (120 FPS)" (`HighRefreshRate`): off, always, or plugged-in, set through
  /// `CommandContext.setHighRefreshRate` as the row's menu sets it. A switch's words set it too (on: Always, off: Off;
  /// `highRefreshRateAliases`). On an engine that can't follow it live (without Chromium patch 0027) Dew asks to
  /// restart, as the row does when Settings isn't open.
  nonisolated static let highRefreshRateNames: [(String, HighRefreshRate)] = [("off", .off), ("always", .on), ("plugged-in", .pluggedIn)]

  /// The switch's words (`parseBool`'s) and the menu's ("When plugged in"), lowercased, for the choice each means.
  nonisolated static let highRefreshRateAliases: [String: String] = {
    var aliases: [String: String] = ["when plugged in": "plugged-in", "when-plugged-in": "plugged-in", "pluggedin": "plugged-in",
                                     "plugged in": "plugged-in"]
    for word in ["true", "on", "yes", "1", "enable", "enabled"] { aliases[word] = "always" }
    for word in ["false", "no", "0", "disable", "disabled"] { aliases[word] = "off" }
    return aliases
  }()

  /// "Favorite rows" (`Preferences.favoriteRows`): how many rows of three favorites a set takes, 2 (six, the default) to
  /// 10. No control of its own (`noControlKeys`): Dew Agent's card and `dew settings` change it, up one row at a time
  /// (`favoriteRowsStepRefusal`), each step with its line (`favoriteRowsLine`), down any number at once. Fewer rows never
  /// take a favorite away (`BrowserLibrary.favoriteLimit`). Synced (`syncs`): the favorites themselves are. A count of
  /// favorites ("12 favorites") sets the rows that hold it; a number alone, or in words, is rows.
  static var favoriteRows: DewSetting {
    // Its own section: the card reads "Favorites › Favorite rows", not a Settings page it isn't on.
    var setting = DewSetting("favorite-rows", section: "Favorites", title: "Favorite rows",
                             kind: .choice(BrowserLibrary.favoriteRowChoices.map(String.init)),
                             keywords: "favorites favourites more rows applets tiles grid limit how many add six nine twelve thirty ten",
                             get: { String($0.context.favoriteRows) },
                             set: { env, value in
                               let before = env.context.favoriteRows
                               env.context.favoriteRows = Int(value).flatMap(BrowserLibrary.favoriteRows(_:)) ?? BrowserLibrary.defaultFavoriteRows
                               // Raised here (not by sync, which sets the preference itself): the grid shows the new room.
                               if env.context.favoriteRows > before { env.context.favoriteRowsRaised(from: before, to: env.context.favoriteRows) }
                             })
    setting.choiceAliases = favoriteRowsAliases
    return setting
  }

  nonisolated static let favoriteRowsAliases: [String: String] = {
    let words = [2: "two", 3: "three", 4: "four", 5: "five", 6: "six", 7: "seven", 8: "eight", 9: "nine", 10: "ten"]
    var aliases: [String: String] = [:]
    for rows in BrowserLibrary.favoriteRowChoices {
      let favorites = rows * BrowserLibrary.favoritesPerRow
      // Rows by their number or its word, favorites only said as such ("12 favorites"): a bare "12" is no number of rows.
      for word in [words[rows], "\(rows) rows", "\(favorites) favorites"].compactMap({ $0 }) { aliases[word] = String(rows) }
    }
    return aliases
  }()

  /// Why "Favorite rows" can't go from `now` to `to` in one change, nil when it can: up only to the next row (any number
  /// fewer at once). Dew Agent's card offers the next row whatever was asked; `dew settings set` says this.
  public nonisolated static func favoriteRowsStepRefusal(now: Int, to: Int) -> String? {
    guard to > now + 1 else { return nil }
    return "favorite-rows goes up one row at a time: \(now + 1) is next (any number below \(now) works too)"
  }

  /// The next step from `now` rows toward `goal`: one row up, never past `goal`; nil once there (or past it).
  public nonisolated static func favoriteRowsNext(now: Int, goal: Int) -> Int? {
    guard now < goal, let next = BrowserLibrary.favoriteRows(now + 1) else { return nil }
    return min(next, goal)
  }

  /// The card's line for a step up to `rows` (Dew Agent's settings card, its title), fixed words, nil for none.
  public nonisolated static func favoriteRowsLine(_ rows: Int) -> String? {
    switch rows {
    case 3: return "Are you sure? Have you tried pinning your pages instead?"
    case 4: return "Pinned pages are right there, you know."
    case 5: return "Five rows. That's a lot of favorites."
    case 6: return "Your sidebar is mostly favorites now."
    case 7: return "Bold choice. (ಠ_ಠ)"
    case 8: return "Are you happy now? :/"
    case 9: return "Do you really think Dew looks better like this? ¯\\_(ツ)_/¯"
    case 10: return "That's it. No more for you. (╯°□°)╯︵ ┻━┻"
    default: return nil
    }
  }

  /// Settings with no control anywhere: Dew Agent's card (with no Show me where) and `dew settings` change them, never
  /// the Settings window or Lazy Search.
  public static let noControlKeys: Set<String> = ["favorite-rows"]

  /// Settings › Advanced "Unload after" (`PageUnloadDelay`), under "Unload unused pages": how long a page you left stays
  /// loaded. This Mac's own, as the switch is (`syncs`). Its words are "3m" … "12h"; Settings' own titles ("3 minutes",
  /// "1 hour") and short forms ("3 min", "60m", "1hr") set it too (`unloadAfterAliases`).
  static var unloadAfter: DewSetting {
    var setting = DewSetting("unload-after", section: "Advanced", title: "Unload pages after",
                             kind: .choice(PageUnloadDelay.allCases.map(\.name)),
                             keywords: "memory ram sleep tabs free idle minutes hours timeout suspend discard",
                             get: { $0.context.pageUnloadDelay.name },
                             set: { env, value in env.context.pageUnloadDelay = PageUnloadDelay(name: value) ?? .standardOnThisMac })
    setting.choiceAliases = unloadAfterAliases
    return setting
  }

  nonisolated static let unloadAfterAliases: [String: String] = {
    var aliases: [String: String] = [:]
    for delay in PageUnloadDelay.allCases {
      let minutes = delay.rawValue / 60
      var words = [delay.title.lowercased(), "\(minutes) min", "\(minutes)min", "\(minutes) minutes", "\(minutes)minutes"]
      if minutes >= 60 {
        let hours = minutes / 60
        words += ["\(hours) hr", "\(hours)hr", "\(hours) hour", "\(hours) hours", "\(minutes)m"]
      }
      for word in words where word != delay.name { aliases[word] = delay.name }
    }
    return aliases
  }()

  static var highRefreshRate: DewSetting {
    var setting = DewSetting("high-refresh-rate", section: "Advanced", title: "High refresh rate (120 FPS)",
                             kind: .choice(highRefreshRateNames.map(\.0)), keywords: "fps promotion 120hz smooth battery plugged power",
                             get: { env in highRefreshRateNames.first { $0.1 == env.context.highRefreshRate }?.0 ?? "plugged-in" },
                             set: { env, value in
                               let mode = highRefreshRateNames.first { $0.0 == value }?.1 ?? .pluggedIn
                               guard mode != env.context.highRefreshRate, !env.context.setHighRefreshRate(mode) else { return }
                               env.modals.present(.modalAlert(AlertCatalog.preferencesChanged(env: env, laterReturnsTo: nil), large: false))
                             })
    setting.choiceAliases = highRefreshRateAliases
    return setting
  }

  /// Settings › General › Site Search's own keywords (`CommandSettings.siteSearchShortcuts`): a keyword typed in the
  /// address bar, then Tab, searches its site. A list (`Kind.list`): each keyword added, changed or removed as the page
  /// does it (`setSiteSearch`, `removeSiteSearch` on the command settings store, which saves them and tells the page and
  /// Lazy Search), with the page's checks and words (`SiteSearchKeywords.problem`). Dew's own keywords aren't the
  /// person's: one of theirs with the same name replaces it, and removing theirs brings it back. Live sync carries each
  /// keyword as its own record (`LiveCommandSettings`'s `sitesearch`), so "Also on your other Macs." on its card.
  static var siteSearch: DewSetting {
    var setting = DewSetting("site-search", section: "General", title: "Site Search", kind: .list,
                             keywords: "keyword keywords search a site address bar bang tab",
                             get: { env in SiteSearchKeywords.entries(env.settings.settings.siteSearchShortcuts).map(\.keyword).joined(separator: ", ") },
                             set: { _, _ in throw DewSettingError.invalidValue(key: "site-search", value: "", expected: siteSearchExpected) })
    setting.list = DewSettingList(
      one: "keyword", many: "keywords", page: .siteSearch,
      items: { env in SiteSearchKeywords.entries(env.settings.settings.siteSearchShortcuts).map { ($0.keyword, $0.address) } },
      check: { name, value in
        let keyword = SiteSearchKeywords.normalizedKeyword(name)
        let address = SiteSearchKeywords.normalizedAddress(value)
        // Its own keyword is never taken: setting one by name adds it or changes its address, as the page's row does.
        if let problem = SiteSearchKeywords.problem(keyword: keyword, address: address.isEmpty ? "https://example.com/?q=%s" : address,
                                                    in: [:], replacing: keyword) {
          throw DewSettingError.invalidItem(key: "site-search", item: name, reason: problem.message)
        }
        return (keyword, address)
      },
      set: { env, name, value in
        if value.isEmpty { env.settings.settings.removeSiteSearch(keyword: name) } else { env.settings.settings.setSiteSearch(keyword: name, address: value, replacing: name) }
      },
      builtIn: { SiteSearchKeywords.replacedBuiltIn($0)?.name },
      isBuiltIn: { SiteSearchKeywords.isBuiltIn($0, address: $1) })
    setting.inCommandSettings = true
    return setting
  }

  nonisolated public static let builtInSiteSearchKey = "site-search-built-in"

  /// Settings › General › Site Search's Built in switches (`CommandSettings.siteSearchOff`): Dew's own keywords, each on
  /// until the person turns it off. A list (`Kind.list`) of the ones turned off, each "off"; an item with no value is on
  /// (`noValue`), so turning one back on is removing it from the list. Changed as the page's switch does it
  /// (`setBuiltInSiteSearch`). Live sync carries each one turned off as its own record (`LiveCommandSettings`'s
  /// `sitesearchoff`).
  static var builtInSiteSearch: DewSetting {
    let key = builtInSiteSearchKey
    var setting = DewSetting(key, section: "General", title: "Site Search", kind: .list,
                             // They take Tab ("gh keeps grabbing my Tab" is this setting); Dew's first keywords and their sites, the ones
                             // that take Tab before a completion, so a question naming either finds it.
                             keywords: "built in built-in keyword keywords turn off on remove disable default reset tab "
                               + SiteSearch.first.map { "\($0.keyword) \($0.name)" }.joined(separator: " "),
                             get: { env in SiteSearchKeywords.turnedOff(env.settings.settings).map(\.keyword).joined(separator: ", ") },
                             set: { _, _ in throw DewSettingError.invalidValue(key: key, value: "", expected: builtInSiteSearchExpected) })
    setting.list = DewSettingList(
      one: "keyword", many: "keywords", page: .siteSearch,
      items: { env in SiteSearchKeywords.turnedOff(env.settings.settings).map { ($0.keyword, "off") } },
      check: { name, value in
        let keyword = SiteSearchKeywords.normalizedKeyword(name)
        guard SiteSearchKeywords.replacedBuiltIn(keyword) != nil else {
          throw DewSettingError.invalidItem(key: key, item: name, reason: "Dew has no built-in keyword \(keyword).")
        }
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || parseBool(value) != nil else {
          throw DewSettingError.invalidItem(key: key, item: name, reason: "It's on or off.")
        }
        return (keyword, value.isEmpty || parseBool(value) == true ? "" : "off")
      },
      set: { env, name, value in env.settings.settings.setBuiltInSiteSearch(keyword: name, on: value.isEmpty) },
      builtIn: { _ in nil },
      isBuiltIn: { _, _ in false },
      noValue: "on")
    setting.inCommandSettings = true
    return setting
  }

  nonisolated static let builtInSiteSearchExpected = "a built-in keyword and on or off, as dew settings set site-search-built-in <keyword> off"

  nonisolated static let siteSearchExpected = "a keyword and its address, as dew settings set site-search <keyword> <address with %s>"

  /// A list setting's item and its value as a card, the chat's Undo list and Help read them (`HelpSettingChange`): what a
  /// Site Search keyword searches ("GitHub"; "YouTube (built in)" with none of theirs).
  /// A built-in one by its site while it's on ("YouTube"), "off" once it's turned off.
  nonisolated public static func itemWord(_ value: String, key: String, item: String, builtInOff: Bool = false) -> String {
    switch key {
    case "site-search": return SiteSearchKeywords.word(value, keyword: item, builtInOff: builtInOff)
    case builtInSiteSearchKey: return value.isEmpty ? SiteSearchKeywords.replacedBuiltIn(item)?.name ?? "on" : value
    default: return HelpSettingChange.word(value)
    }
  }

  /// What a list setting's item is called, one and more ("keyword", "keywords"), for its card's title.
  nonisolated public static let itemNames: [String: (one: String, many: String)] = ["site-search": ("keyword", "keywords"),
                                                                                      builtInSiteSearchKey: ("keyword", "keywords")]

  /// Why Nightly updates can't change in a copy without a beta feed (a local or test build).
  static let nightlyUnavailable = "this copy of Dew doesn't update itself."

  /// Settings › AI › Tidy pages › "How Tidy sorts" (`DewAgentSettings.tidyInstructions`): text, cleaned
  /// (`AISettingsSheets.Tidy.clean`), at most `AISettingsSheets.Tidy.maximumLength` characters; empty clears it.
  static var tidyInstructions: DewSetting {
    var setting = DewSetting("tidy-instructions", section: "AI", title: "How Tidy sorts", kind: .text,
                             get: { $0.backend?.dewAgentSettings.tidyInstructions ?? "" },
                             set: { env, value in env.backend?.dewAgentSettings.tidyInstructions = value })
    setting.clean = { value in
      let cleaned = AISettingsSheets.Tidy.clean(value)
      guard cleaned.count <= AISettingsSheets.Tidy.maximumLength else {
        throw DewSettingError.invalidValue(key: "tidy-instructions", value: value,
                                           expected: "at most \(AISettingsSheets.Tidy.maximumLength) characters, or nothing to clear it")
      }
      return cleaned
    }
    return setting
  }

  /// Settings › AI: "ai" (every feature) and "ai-<feature>" for each one (`AIControls`).
  static var aiSwitches: [DewSetting] {
    let master = DewSetting("ai", section: "AI", title: "AI (off: nothing is sent to an AI model)", kind: .bool,
                            get: { String($0.backend?.ai.enabled ?? false) },
                            set: { env, value in env.backend?.ai.enabled = value == "true" })
    return [master] + AIFeature.synced.map { feature in
      DewSetting(feature.settingKey, section: "AI", title: feature.title, kind: .bool,
                 get: { String($0.backend?.ai.isSwitchedOn(feature) ?? false) },
                 set: { env, value in env.backend?.ai.set(feature, on: value == "true") })
    }
  }

  /// A built-in engine by name (its saved one, or the one Dew shows: "Kagi", "Brave Search"), or a web address with `%s`
  /// where the words go, saved so (`[searchTerms]`, which Dew wrote before, means the same), and an address ending in `=`
  /// gets it added. (Settings adds it to any query, but `?q=x` would search for `x` and the terms run together.)
  /// `SearchEngine(rawValue:)` takes any text as a template, and a search with that one goes nowhere.
  static func searchEngine(from text: String) throws -> SearchEngine {
    let builtIn = SearchEngine.allCases.first { engine in
      if case .custom = engine { return false }
      return engine.rawValue.caseInsensitiveCompare(text) == .orderedSame || engine.name.caseInsensitiveCompare(text) == .orderedSame
    }
    if let builtIn { return builtIn }
    let placeholder = SearchEngine.placeholder
    var template = text.replacingOccurrences(of: placeholder + SearchEngine.legacyPlaceholder, with: placeholder)
      .replacingOccurrences(of: SearchEngine.legacyPlaceholder, with: placeholder)
    let invalid = DewSettingError.invalidValue(key: "search-engine", value: text, expected: "an engine's name (google, duckDuckGo…) or a web address with \(placeholder) in it")
    guard let url = URL(string: template.replacingOccurrences(of: placeholder, with: "x")), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
          url.host != nil else { throw invalid }
    if !template.contains(placeholder), template.hasSuffix("=") { template += placeholder }
    guard template.contains(placeholder) else { throw invalid }
    // A built-in engine's own address (Kagi's, with `%s`) is that engine, as it is once loaded again.
    return SearchEngine(rawValue: template)
  }

  /// What Dew Agent's Help may do with a setting. Enforced by Dew Agent's own code, never left to the model.
  public enum HelpAccess: String, Sendable {
    /// Dew Agent proposes the change on a card; it's made only when the person presses Change, and can be undone.
    case card
    /// Dew Agent explains it and opens Settings there; only the person changes it. Every setting not listed in
    /// `helpCardKeys` is this, a new one included, until someone decides otherwise.
    case showOnly = "show-only"
  }

  /// The settings Dew Agent may change with a card: General's look and behavior (the app icon and the personal theme's
  /// colors included), Nightly updates (asking to change the channel to nightly works; both feeds are Dew's own signed
  /// builds), Websites' previews, peeks and fitting wide pages, whether links from other apps preview in the
  /// mini-window first (not a security switch), the search engine, the translation language, Shortcuts' mapping,
  /// conflicts and modifiers, Advanced's performance switches, and the plain switches Dew Agent could otherwise only
  /// explain (Page previews, Suggestions, Ask before quitting, Blur behind Lazy Search, One shortcut enters and leaves
  /// Focus mode, the cheat sheet's Expert Mode, Label windows in Mission Control, the Stoplight island). Never cookies, notifications from pages, AI's switches, agents' access
  /// (`command-line`), sync or anything else a page's injected text would want changed.
  /// The one AI setting a card may change is Tidy's instructions: it sends nothing new anywhere and
  /// only shapes how Tidy sorts, within Tidy's own rules. Site Search's keywords take cards too: a keyword only
  /// searches when the person types it, and the card shows the address it would search.
  public static let helpCardKeys: Set<String> = [
    "theme", "theme-colors", "app-icon", "animations", "always-show-top-bar", "sidebar-position", "address-bar-in-sidebar", "stoplight-island", "sidebar-spacing", "text-size", "url-in-title-bar",
    "reduce-hints", "tips", "page-previews", "suggestions", "pinned-pages-first", "downloads-folder", "nightly-updates",
    "preview-links", "peek-favorite-links", "peek-pinned-page-links", "link-preview", "new-page-position", "workspace-switch-landing", "fit-wide-pages", "auto-picture-in-picture", "remember-side-page-per-workspace",
    "search-engine", "translation-language",
    "shortcut-mapping", "single-key-shortcuts", "shortcut-conflicts", "override-modifier", "same-key-for-focus-mode",
    "quit-protection", "expert-mode", "blur-behind-search",
    "unload-unused-pages", "unload-after", "fade-unloaded-icons", "high-refresh-rate", "hardware-video-on-youtube",
    "tidy-instructions", "site-search", "site-search-built-in", "mission-control-labels", "auto-collapse-ask-dew",
    "favorite-rows",
  ]

  public static func helpAccess(_ key: String) -> HelpAccess { helpCardKeys.contains(key) ? .card : .showOnly }

  /// The Settings window's rows with no setting here, so neither Dew Agent nor `dew settings` can change them, and why, by
  /// their anchor in Settings' search (`SettingsSearch.entries`). A row added to Settings is a setting here or on this
  /// list (a test checks it): Dew Agent must not miss a switch because nobody added it.
  public static let notInCatalog: [String: String] = [
    // Done another way.
    "preferences.find.default-browser": "macOS asks the person; the Set as default browser command asks it",
    "preferences.find.buttons": "Dew Agent's buttons tool changes them",
    "preferences.find.page-features": "a sheet of the six page features' switches, each its own ai- setting",
    "preferences.find.reset-buttons": "Dew Agent's buttons tool resets them",
    "preferences.find.reset-icons": "Dew Agent's buttons tool resets them",
    "preferences.find.always-show-tab-bar": "the strip's show and hide is the sidebar's: the Toggle Sidebar command does it",
    // Lists, not a switch or a choice: each its own decision (Site Search's keywords are `site-search`, a list setting).
    "preferences.waypoints": "a list of rules, on its own page",
    "preferences.find.never-translate": "a list the translator's Don't show for… adds to",
    // Privacy and security: which apps skip the mini-window, what blocks trackers, what websites keep.
    "preferences.find.apps-without-asking": "which apps' links skip the mini-window is the person's, from the link's own prompt",
    "preferences.find.ad-blocker": "blocking ads and trackers is the person's: a page's text would want it off",
    "preferences.find.website-data": "it deletes websites' cookies and storage",
    "preferences.find.site-settings": "each site's own settings are a list, on its own sheet",
    // Dew Agent's own permissions and what other agents may do: only the person grants them.
    "preferences.find.auto-mode": "Dew Agent's own permissions",
    "preferences.find.auto-sites": "Dew Agent's own permissions",
    "preferences.find.auto-sign-ins": "Dew Agent's own permissions",
    "preferences.find.coordinate-agents": "Dew Agent's own permissions",
    "preferences.find.ai-files": "AI's switches are the person's, as every ai- setting",
    "preferences.find.ai-agents": "AI's switches are the person's, as every ai- setting",
    "preferences.find.dew-command": "what other agents may do in Dew is the person's",
    "preferences.find.mcp-server": "what other agents may do in Dew is the person's",
    "preferences.find.full-access": "what other agents may do in Dew is the person's",
    "preferences.find.agent-access": "what other agents may do in Dew is the person's",
    // Hindsight keeps what the person read: privacy.
    "preferences.find.hindsight": "Hindsight keeps what the person read: the person's",
    "preferences.find.hindsight-keep": "Hindsight keeps what the person read, and a shorter time deletes some",
    "preferences.find.hindsight-export": "it writes what the person read to files",
    "preferences.find.hindsight-skips": "Hindsight keeps what the person read: the person's",
    // Passwords and the account.
    "preferences.find.password-manager": "passwords are the person's",
    "preferences.find.fill-cards-addresses": "cards and addresses are the person's, as passwords are",
    "preferences.find.sign-in": "the account is the person's",
    "preferences.find.restore-version": "it replaces the sidebar and Shelves",
    "preferences.find.delete-account": "the account is the person's",
    "preferences.find.reset-account": "the account is the person's, and it deletes what's synced",
    // Plan & usage: money, the person's.
    "preferences.find.buy-credits": "it charges the person's card",
    "preferences.find.auto-top-up": "it charges the person's card on its own",
    "preferences.find.manage-billing": "the card, invoices and plan are the person's",
  ]

  /// Whether a card may set `key` to `value` (already checked: `check`). Two take only safe values from a card: the
  /// search engine only a built-in one (a custom address template, which a page's text could plant, is the person's),
  /// and the downloads folder only "ask", Downloads or Desktop (another folder could be one macOS runs files from,
  /// such as LaunchAgents).
  public static func helpCardAllows(_ key: String, _ value: String, home: String = NSHomeDirectory()) -> Bool {
    helpCardValue(key, value, home: home) != nil
  }

  /// The value a card sets for `key` (`value` already checked: `check`), or nil when a card may not set it to that.
  /// Besides the search engine and the downloads folder (above): the top bar and the address in the title bar only
  /// turn on from a card, since turning both off keeps a page's address out of sight, as a phishing page would want.
  /// The downloads folder is set as the canonical folder (the home folder's Downloads or Desktop), whatever spelling or
  /// link named it.
  public static func helpCardValue(_ key: String, _ value: String, home: String = NSHomeDirectory()) -> String? {
    guard helpAccess(key) == .card else { return nil }
    switch key {
    case "search-engine":
      guard let engine = try? searchEngine(from: value) else { return nil }
      if case .custom = engine { return nil }
      // As it's saved, so "Kagi" asked for when Kagi is the engine is no change.
      return engine.rawValue
    case "downloads-folder":
      if value == "ask" { return value }
      let given = URL(fileURLWithPath: (value as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
      for folder in ["Downloads", "Desktop"] {
        let canonical = home + "/" + folder
        if given == canonical || given == URL(fileURLWithPath: canonical).resolvingSymlinksInPath().path { return canonical }
      }
      return nil
    case "always-show-top-bar", "url-in-title-bar":
      return value == "true" ? value : nil
    default:
      return value
    }
  }

  /// Whether live sync carries the setting to the person's other Macs: the theme, notifications from pages, the
  /// translation language, the mini-window preview (the library's record, `LiveSyncRecords.libraryRecord`) and the preference switches that aren't the Mac's own (`LiveSyncRecords.preferencesRecord`),
  /// and the keyboard and search settings but for the override key (`CommandSettings.accountSettings`).
  public static func syncs(_ key: String) -> Bool {
    // The personal theme's colors go with the theme (`LiveSyncRecords.preferencesRecord`'s customTheme).
    if ["theme", "theme-colors", "notifications", "translation-language", "tidy-instructions", "link-preview", "new-page-position",
        "workspace-switch-landing", "favorite-rows"].contains(key) { return true }
    if key == "override-modifier" || key == "unload-after" { return false }
    if ["search-engine", "shortcut-mapping", "shortcut-conflicts"].contains(key) { return true }
    guard let setting = setting(key) else { return false }
    if setting.inCommandSettings { return true }
    guard let preference = setting.preference else { return false }
    return !LiveSyncRecords.perMacSwitches.contains(preference)
  }

  /// Why `key` can't change now, nil when it can: the theme isn't changed from an incognito workspace
  /// (`CommandContext.themeLockedByIncognito`).
  public static func unavailableReason(_ key: String, env: CommandEnvironment) -> String? {
    if key == "sign-in-prompts", !env.context.showsSignInPrompts { return "this version of Dew doesn't have it yet." }
    if key == "nightly-updates", env.context.nightlyUpdatesDefaults == nil { return nightlyUnavailable }
    if (key == "always-show-top-bar" || key == "url-in-title-bar"), env.context.sidebarAddressSelected {
      return "the address bar is in the sidebar."
    }
    if key == "always-show-top-bar", env.context.sidebarPlacement.topBarHidesWithSidebar {
      return "with the sidebar at the top, the top bar shows and hides with the sidebar."
    }
    if key == "stoplight-island", !env.context.offersStoplightIsland {
      return "it only works with the address bar in a sidebar on the right."
    }
    if key == "new-page-position", env.context.boolPreference(.classicSidebar) {
      return "Classic sidebar always opens new pages at the bottom."
    }
    if isHidden(key, env: env) { return "it's only for the accounts trying it." }
    return ["theme", "theme-colors"].contains(key) && env.context.themeLockedByIncognito ? ThemePickerView.incognitoMessage : nil
  }

  /// A switch this account doesn't have: Classic sidebar without its flag (`CommandContext.showsClassicSidebar`), and
  /// Sign-in prompts on an engine without FedCM (`CommandContext.showsSignInPrompts`), and Nightly updates in a copy
  /// without a beta feed (`CommandContext.nightlyUpdatesDefaults`); or one that doesn't apply now: Always show top bar
  /// with the sidebar at the top (`SidebarPlacement.topBarHidesWithSidebar`, its value kept for the other placements),
  /// and Stoplight island unless the address is in a right sidebar (`CommandContext.offersStoplightIsland`).
  /// Not in Settings or Lazy Search, `dew settings set` refuses it, and so does Dew Agent before any card.
  public static func isHidden(_ key: String, env: CommandEnvironment) -> Bool {
    (key == "classic-sidebar" && !env.context.showsClassicSidebar) || (key == "developer-mode" && !env.context.showsDeveloperMode)
      || (key == "sign-in-prompts" && !env.context.showsSignInPrompts)
      || (key == "nightly-updates" && env.context.nightlyUpdatesDefaults == nil)
      || ((key == "always-show-top-bar" || key == "url-in-title-bar") && env.context.sidebarAddressSelected)
      || (key == "always-show-top-bar" && env.context.sidebarPlacement.topBarHidesWithSidebar)
      || (key == "stoplight-island" && !env.context.offersStoplightIsland)
  }

  static func refuseInIncognito(_ key: String, _ env: CommandEnvironment) throws {
    guard let reason = unavailableReason(key, env: env) else { return }
    throw DewSettingError.unavailable(key: key, reason: reason)
  }

  public static func setting(_ key: String) -> DewSetting? {
    let given = key.lowercased().replacingOccurrences(of: "_", with: "-")
    let wanted = EarlierNames.settingNames[given] ?? given  // a script's name from before pinned pages had theirs
    return all.first { $0.key == wanted }
  }

  /// "Ask before using Keep loaded" (`Preferences.askBeforeKeepingLoaded`): read by anyone, turned back on by anyone,
  /// turned off only by the person, in Settings or in the warning's ⌄ (`BrowserActions.setKeepLoaded`), which set it
  /// themselves. This path (`dew settings set`: an agent, a script) never turns it off: nothing but the person stops the
  /// warning that a page will keep using memory.
  static var askBeforeKeepLoaded: DewSetting {
    var setting = DewSetting("ask-before-keep-loaded", section: "Advanced", title: "Ask before using Keep loaded", kind: .bool,
                             get: { String($0.context.boolPreference(.askBeforeKeepingLoaded)) },
                             set: { env, value in
                               guard value == "true" else {
                                 throw DewSettingError.unavailable(key: "ask-before-keep-loaded", reason: askBeforeKeepLoadedRefusal)
                               }
                               env.context.setBoolPreference(.askBeforeKeepingLoaded, true)
                             })
    setting.preference = .askBeforeKeepingLoaded
    return setting
  }
  /// Why an agent can't turn it off.
  public static let askBeforeKeepLoadedRefusal = "only the person turns off Keep loaded's warning, in Settings › Advanced."

  /// The shortcut style, by its name (`ShortcutMappingMode.name`): Modern or Classic. Classic's old name still sets it
  /// (`ShortcutMappingMode.oldNames`).
  static var shortcutMapping: DewSetting {
    var setting = DewSetting("shortcut-mapping", section: "Shortcuts", title: "Shortcut mapping",
                             kind: .choice(ShortcutMappingMode.allCases.map(\.name)),
                             get: { $0.settings.settings.shortcutMappingMode.name },
                             set: { env, value in env.setMappingMode(ShortcutMappingMode(name: value) ?? .modern) })
    setting.choiceAliases = ShortcutMappingMode.oldNames
    return setting
  }

  /// Checks `value` against the setting's kind (yes/no/on/off/1/0 for switches) and applies it; returns the new value.
  @discardableResult
  public static func set(_ key: String, to value: String, env: CommandEnvironment) throws -> String {
    let (setting, normalized) = try check(key, value)
    if isHidden(setting.key, env: env) {
      throw DewSettingError.unavailable(key: setting.key, reason: unavailableReason(setting.key, env: env) ?? "it's only for the accounts trying it.")
    }
    try setting.set(env, normalized)
    return setting.get(env)
  }

  /// The setting and `value` as it would be set (yes/no/on/off/1/0 become true/false, a choice its own spelling),
  /// without setting it (Help's card shows this first). A value only applying can refuse (a folder that's gone) still
  /// throws then.
  public static func check(_ key: String, _ value: String) throws -> (DewSetting, String) {
    guard let setting = setting(key) else { throw DewSettingError.unknownKey(key) }
    let normalized: String
    switch setting.kind {
    case .bool:
      guard let flag = parseBool(value) else { throw DewSettingError.invalidValue(key: setting.key, value: value, expected: "on or off") }
      normalized = String(flag)
    case .choice(let choices):
      guard let match = choices.first(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) ?? setting.choiceAliases[value.lowercased()] else {
        throw DewSettingError.invalidValue(key: setting.key, value: value, expected: choices.joined(separator: ", "))
      }
      normalized = match
    case .list:
      throw DewSettingError.invalidValue(key: setting.key, value: value, expected: "an item and its value: dew settings set \(setting.key) <item> <value>")
    case .text:
      if let clean = setting.clean {
        normalized = try clean(value)
        break
      }
      guard !value.isEmpty else { throw DewSettingError.invalidValue(key: setting.key, value: value, expected: "a value") }
      normalized = value
    }
    return (setting, normalized)
  }

  // MARK: List settings

  /// A list setting's item's value now ("" when the person has none of that name).
  public static func item(_ key: String, _ name: String, env: CommandEnvironment) throws -> String {
    let (_, list) = try listSetting(key)
    let wanted = (try? list.check(name, "").name) ?? name
    return list.items(env).first { $0.name == wanted }?.value ?? ""
  }

  /// Adds a list setting's item or changes its value, through the path its Settings page takes; an empty value removes
  /// it. Returns its value now.
  @discardableResult
  public static func setItem(_ key: String, _ name: String, to value: String, env: CommandEnvironment) throws -> String {
    let (setting, list) = try listSetting(key)
    if isHidden(setting.key, env: env) {
      throw DewSettingError.unavailable(key: setting.key, reason: unavailableReason(setting.key, env: env) ?? "it's only for the accounts trying it.")
    }
    let (kept, keptValue) = try list.check(name, value.trimmingCharacters(in: .whitespacesAndNewlines))
    list.set(env, kept, keptValue)
    return try item(setting.key, kept, env: env)
  }

  static func listSetting(_ key: String) throws -> (DewSetting, DewSettingList) {
    guard let setting = setting(key) else { throw DewSettingError.unknownKey(key) }
    guard let list = setting.list else {
      throw DewSettingError.invalidValue(key: setting.key, value: key, expected: "a list setting (this one takes a value: dew settings set \(setting.key) <value>)")
    }
    return (setting, list)
  }

  nonisolated public static func parseBool(_ value: String) -> Bool? {
    switch value.lowercased() {
    case "true", "on", "yes", "1", "enable", "enabled": return true
    case "false", "off", "no", "0", "disable", "disabled": return false
    default: return nil
    }
  }
}
