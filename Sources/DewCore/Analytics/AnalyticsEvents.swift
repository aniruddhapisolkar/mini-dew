import Foundation

/// Every event Dew sends (docs/analytics.md lists them for people; `AnalyticsEventsTests` keeps the two the same).
/// Add one here, with its line in `catalog` and in the doc, and call `Analytics.capture` where it happens.
public extension AnalyticsEvent {
  // MARK: The app's life

  /// Dew is up (`first`: this Mac's first launch that could send).
  static func appLaunched(first: Bool) -> AnalyticsEvent {
    AnalyticsEvent("app_launched", ["first_launch": .bool(first)], sentInPrivate: true)
  }

  /// The first time Dew is in front on a calendar day: what retention (D1 to D30), DAU / WAU / MAU and growth accounting
  /// (new, retained, resurrected, churned) are read from. Carries the day's "who" snapshot.
  static func activeDay(who: AnalyticsWho) -> AnalyticsEvent {
    AnalyticsEvent("active_day", person: who.properties, sentInPrivate: true)
  }

  /// The first launch on another build.
  static func appUpdated(fromBuild: String, toBuild: String) -> AnalyticsEvent {
    AnalyticsEvent("app_updated", ["from_build": .string(fromBuild), "to_build": .string(toBuild)], sentInPrivate: true)
  }

  /// An update check found newer builds that all skip this one (their floor is above it) and no in-between release
  /// to update through: this Mac can't update until one is
  /// listed. `floor`: the lowest build those releases update from. Once a day at most, as checks run hourly.
  static func updateNoWayUp(fromBuild: String, floor: Int) -> AnalyticsEvent {
    AnalyticsEvent("update_no_way_up", ["from_build": .string(fromBuild), "floor": .int(floor)], sentInPrivate: true,
                   oncePerDay: "update_no_way_up")
  }

  /// Settings › General › "Share usage stats" was turned off: the last event, so the team sees which accounts are off.
  static let analyticsTurnedOff = AnalyticsEvent("analytics_turned_off", sentInPrivate: true)

  // MARK: Account, setup

  static func signedIn(method: String?) -> AnalyticsEvent {
    AnalyticsEvent("signed_in", ["method": .string(method ?? "unknown")], sentInPrivate: true)
  }

  /// The person logged out (not a session the server ended).
  static let signedOut = AnalyticsEvent("signed_out", sentInPrivate: true)

  /// A page of the first-run setup came up (`OnboardingPage`): where people stop.
  static func setupPageShown(_ page: String) -> AnalyticsEvent {
    AnalyticsEvent("setup_page_shown", ["page": .string(page)], sentInPrivate: true)
  }

  /// Setup's last page was passed. `short`: the two-page one, for an account already set up on another Mac.
  static func setupFinished(short: Bool) -> AnalyticsEvent {
    AnalyticsEvent("setup_finished", ["path": short ? "short" : "full"], sentInPrivate: true)
  }

  /// Dew became the default browser from inside Dew (`from`: "setup" or "settings").
  static func defaultBrowserSet(from: String) -> AnalyticsEvent {
    AnalyticsEvent("default_browser_set", ["from": .string(from)], sentInPrivate: true)
  }

  /// An import from another browser ended. Counts only: nothing of what came over.
  static func importFinished(_ summary: BrowserImportSummary) -> AnalyticsEvent {
    AnalyticsEvent("import_finished", [
      "browser": .string(summary.browser.rawValue), "failed": .bool(!summary.failures.isEmpty),
      "workspaces": .int(summary.workspaces), "pages": .int(summary.tabs), "bookmarks": .int(summary.bookmarks),
      "history_items": .int(summary.historyItems), "passwords": .int(summary.passwords), "extensions": .int(summary.extensions.count),
    ], sentInPrivate: true)
  }

  /// A report was sent to the team (`kind`: problem, idea…): never its words.
  static func reportSent(kind: String) -> AnalyticsEvent { AnalyticsEvent("report_sent", ["kind": .string(kind)], sentInPrivate: true) }

  // MARK: Commands, Lazy Search, settings

  /// A command ran. `command`: Dew's own id for it (`CommandID`, public in the code); one the person made is "custom".
  /// The ones pressed over and over (`repeatedAllDay`) are sent once a day per command and source.
  static func commandUsed(_ id: CommandID, source: AnalyticsCommandSource) -> AnalyticsEvent {
    let command = id.rawValue.hasPrefix(UserCommands.prefix) ? "custom" : id.rawValue
    let repeats = repeatedAllDay.contains(id)
    return AnalyticsEvent("command_used", ["command": .string(command), "source": .string(source.rawValue), "once_a_day": .bool(repeats)],
                          oncePerDay: repeats ? "\(command)/\(source.rawValue)" : nil)
  }

  /// Scrolling, stepping through pages and workspaces, back and forward, zoom: who uses them, not each press.
  static let repeatedAllDay: Set<CommandID> = [
    .smoothScrollUp, .smoothScrollDown, .smoothScrollLeft, .smoothScrollRight, .smoothScrollUpInSide, .smoothScrollDownInSide,
    .smoothScrollLeftInSide, .smoothScrollRightInSide, .previousPage, .nextPage, .previousPageInSideView, .nextPageInSideView,
    .previousPageInActive, .nextPageInActive, .recentPageNext, .recentPagePrevious, .previousLastAccessedPage,
    .nextLastAccessedPage, .previousWorkspace, .nextWorkspace, .goBack, .goForward, .goBackInSideView, .goForwardInSideView,
    .goBackInActive, .goForwardInActive, .zoomIn, .zoomOut, .zoomTextIn, .zoomTextOut,
  ]

  /// A row was picked in Lazy Search. `result`: the kind of row (`LazySearchAction.analyticsKind`), never what was typed.
  static func lazySearchUsed(result: String) -> AnalyticsEvent {
    AnalyticsEvent("lazy_search_used", ["result": .string(result)])
  }

  /// A switch in Settings was flipped (`AppPreference`'s name, and what it is now).
  static func settingChanged(_ setting: String, on: Bool) -> AnalyticsEvent {
    AnalyticsEvent("setting_changed", ["setting": .string(setting), "on": .bool(on)], sentInPrivate: true)
  }

  // MARK: Pages

  /// A page opened in the sidebar. `kind`: "new_page" (⌘T, the + buttons), "subpage" (a link opened under its page) or
  /// "page" (anything else: a link, an address, a copy).
  static func pageCreated(kind: String, inSide: Bool) -> AnalyticsEvent {
    AnalyticsEvent("page_created", ["kind": .string(kind), "in_side": .bool(inSide)])
  }

  /// A page was marked as done (closed) on purpose.
  static let pageClosed = AnalyticsEvent("page_closed")

  /// Pages were pinned or unpinned (`pages`: how many at once; `folder`: with their folder).
  static func pagePinChanged(pinned: Bool, pages: Int = 1, folder: Bool = false) -> AnalyticsEvent {
    AnalyticsEvent(pinned ? "page_pinned" : "page_unpinned", ["pages": .int(pages), "folder": .bool(folder)])
  }

  /// The person moved a page to another workspace.
  static let pageMovedToWorkspace = AnalyticsEvent("page_moved_to_workspace")

  /// A page went to the side (split view).
  static let splitViewOpened = AnalyticsEvent("split_view_opened")

  /// A mini-window opened (`fromOtherApp`: for a link clicked in another app).
  static func miniWindowOpened(fromOtherApp: Bool) -> AnalyticsEvent {
    AnalyticsEvent("mini_window_opened", ["from_other_app": .bool(fromOtherApp)])
  }

  /// A link opened in Peek, over its page.
  static let peekOpened = AnalyticsEvent("peek_opened")

  /// A favorite was added to the tiles: a page pinned there ("page"), or a new one from the picker ("new").
  static func favoriteAdded(from: String) -> AnalyticsEvent { AnalyticsEvent("favorite_added", ["from": .string(from)]) }

  /// A favorite was unpinned (it is a page again).
  static let favoriteRemoved = AnalyticsEvent("favorite_removed")

  /// A favorite was opened: who uses them, not each click.
  static let favoriteOpened = AnalyticsEvent("favorite_opened", oncePerDay: "favorite_opened")

  static func folderCreated(divider: Bool) -> AnalyticsEvent {
    AnalyticsEvent("folder_created", ["kind": divider ? "divider" : "folder"])
  }

  static func folderMarkedDone(pages: Int) -> AnalyticsEvent { AnalyticsEvent("folder_marked_done", ["pages": .int(pages)]) }

  /// Clean up (the tornado): a workspace's loose pages marked as done at once.
  static func workspaceCleanedUp(pages: Int) -> AnalyticsEvent { AnalyticsEvent("workspace_cleaned_up", ["pages": .int(pages)]) }

  static func focusModeChanged(on: Bool) -> AnalyticsEvent { AnalyticsEvent("focus_mode_changed", ["on": .bool(on)]) }

  static let pictureInPictureUsed = AnalyticsEvent("picture_in_picture_used")

  static let downloadStarted = AnalyticsEvent("download_started")

  // MARK: Workspaces

  static func workspaceCreated(isPrivate: Bool) -> AnalyticsEvent {
    AnalyticsEvent("workspace_created", ["private": .bool(isPrivate)], sentInPrivate: true)
  }

  static let workspaceDeleted = AnalyticsEvent("workspace_deleted")
  static let workspaceArchived = AnalyticsEvent("workspace_archived")

  // MARK: Extensions, passwords, suggestions, tweaks

  /// An extension was installed or removed: never which.
  static let extensionInstalled = AnalyticsEvent("extension_installed")
  static let extensionRemoved = AnalyticsEvent("extension_removed")

  /// A password was saved or filled: never where.
  static let passwordSaved = AnalyticsEvent("password_saved")
  static let passwordFilled = AnalyticsEvent("password_filled")

  /// A saved card was filled into a page.
  static let cardFilled = AnalyticsEvent("card_filled")

  /// One of Dew's suggestions was answered. `kind`: Dew's name for the suggestion ("address-in-title-bar"), never its site.
  static func suggestionAnswered(kind: String, answer: String) -> AnalyticsEvent {
    AnalyticsEvent("suggestion_answered", ["kind": .string(kind), "answer": .string(answer)])
  }

  // MARK: Encrypted sync

  /// End-to-end encryption was turned on for the account (`from`: settings or nudge). Sent with a private workspace in
  /// front too: it's the account's, not what's done there.
  static func encryptionTurnedOn(from: String) -> AnalyticsEvent {
    AnalyticsEvent("encryption_turned_on", ["from": .string(from)], sentInPrivate: true)
  }

  /// This Mac finished encrypting what it had synced (`migrated`), after making the account's key: how long it took.
  static func encryptionFinished(seconds: Int) -> AnalyticsEvent {
    AnalyticsEvent("encryption_finished", ["seconds": .int(seconds)], sentInPrivate: true)
  }

  /// A Mac without the account's key got it (`method`: icloud, allow or code).
  static func syncKeyJoined(method: String) -> AnalyticsEvent {
    AnalyticsEvent("sync_key_joined", ["method": .string(method)], sentInPrivate: true)
  }

  /// A tweak was kept (`kind`: page, command or rule).
  static func tweakAdded(kind: String) -> AnalyticsEvent { AnalyticsEvent("tweak_added", ["kind": .string(kind)]) }

  // MARK: Agents

  /// An outside agent used Dew through the `dew` tool today (`agent`: "claude-code", "codex"…; "app" for a terminal or
  /// a script, "unknown" otherwise). Once a day per agent.
  static func agentActiveDay(agent: String) -> AnalyticsEvent {
    AnalyticsEvent("agent_active_day", ["agent": .string(agent)], sentInPrivate: true, oncePerDay: "agent/\(agent)")
  }
}

/// The daily "who" snapshot (`active_day`'s `$set`): fixed choices and counts, kept on the person in PostHog.
public struct AnalyticsWho: Sendable, Equatable {
  public var workspaces = 0
  public var pages = 0
  public var pinnedPages = 0
  public var folders = 0
  public var favorites = 0
  public var extensions = 0
  public var tweaks = 0
  public var profiles = 0
  public var remappedShortcuts = 0
  public var isDefaultBrowser = false
  public var searchEngine = ""
  public var theme = ""
  public var shortcutStyle = ""
  public var highRefreshRate = ""
  public var linkPreviews = ""
  public var syncOn = false
  public var agentsAllowed = false
  public var aiOn = false
  public var hindsightOn = false
  public var animations = false
  public var hints = false
  public var pagePreviews = false
  public var suggestions = false
  public var nightlyUpdates = false

  public init() {}

  var properties: [String: AnalyticsValue] {
    ["workspaces": .int(workspaces), "pages": .int(pages), "pinned_pages": .int(pinnedPages),
     "folders": .int(folders), "favorites": .int(favorites), "extensions": .int(extensions), "tweaks": .int(tweaks), "profiles": .int(profiles),
     "remapped_shortcuts": .int(remappedShortcuts), "default_browser": .bool(isDefaultBrowser),
     "search_engine": .string(searchEngine), "theme": .string(theme),
     "shortcut_style": .string(shortcutStyle), "high_refresh_rate": .string(highRefreshRate), "link_previews": .string(linkPreviews),
     "sync_on": .bool(syncOn), "agents_allowed": .bool(agentsAllowed), "ai_on": .bool(aiOn), "hindsight_on": .bool(hindsightOn),
     "animations": .bool(animations), "hints": .bool(hints), "page_previews": .bool(pagePreviews), "suggestions": .bool(suggestions),
     "nightly_updates": .bool(nightlyUpdates)]
  }
}

public extension AnalyticsEvent {
  /// One line of the public list.
  struct CatalogEntry: Sendable {
    public let name: String
    public let when: String
    public let carries: String
  }

  /// Every event name, when it is sent and what it carries: the browser's own (`baseCatalog`, docs/analytics.md's
  /// table) and what the private side adds (`DewExtras`), listed with its code.
  static var catalog: [CatalogEntry] { baseCatalog + (DewExtras.core?.analyticsCatalog ?? []) }

  /// The browser's own events: docs/analytics.md's table.
  static let baseCatalog: [CatalogEntry] = [
    .init(name: "app_launched", when: "Dew starts", carries: "whether it's this Mac's first launch"),
    .init(name: "active_day", when: "the first time Dew is in front each day",
          carries: "the \"who\" snapshot: counts of workspaces, pages, pinned pages, folders, favorites, extensions, tweaks, profiles and shortcuts you changed; default browser or not; search engine; theme; shortcut style; high refresh rate; link previews; and whether sync, agents, AI, Hindsight, animations, hints, page previews, suggestions and nightly updates are on"),
    .init(name: "app_updated", when: "the first launch on another build", carries: "the build before and the build now"),
    .init(name: "update_no_way_up", when: "an update check finds newer builds but none this build can update to",
          carries: "this build and the oldest build the newer ones update from"),
    .init(name: "analytics_turned_off", when: "\"Share usage stats\" is turned off", carries: "nothing; it is the last event"),
    .init(name: "signed_in", when: "a sign-in finishes", carries: "email, Apple or Google"),
    .init(name: "signed_out", when: "you log out", carries: "nothing"),
    .init(name: "setup_page_shown", when: "a page of the first-run setup comes up", carries: "which page (import, apps, passwords, look, appIcon, basics, browsing, ai, agents, sync, defaultBrowser, joinSync, welcome)"),
    .init(name: "setup_finished", when: "setup's last page is passed", carries: "the full setup or the short one"),
    .init(name: "default_browser_set", when: "Dew becomes the default browser from inside Dew", carries: "from setup or from Settings"),
    .init(name: "import_finished", when: "an import from another browser ends",
          carries: "which browser, whether a part failed, and how many workspaces, pages, bookmarks, history items, passwords and extensions came over"),
    .init(name: "report_sent", when: "you send the team a report", carries: "problem or idea, never its words"),
    .init(name: "command_used", when: "a command runs",
          carries: "Dew's id for the command (your own commands are \"custom\"), and how: shortcut, Lazy Search, menu, button or agent. Scrolling, next and previous page or workspace, back, forward and zoom are sent once a day each"),
    .init(name: "lazy_search_used", when: "a row is picked in Lazy Search", carries: "the kind of row (page, history, command, search…), never what was typed"),
    .init(name: "setting_changed", when: "a switch in Settings is flipped", carries: "which switch, and on or off"),
    .init(name: "page_created", when: "a page opens in the sidebar", carries: "a New Page, a subpage or another page; main or side"),
    .init(name: "page_closed", when: "a page is marked as done on purpose", carries: "nothing"),
    .init(name: "page_pinned", when: "pages are pinned", carries: "how many, and whether it was their folder"),
    .init(name: "page_unpinned", when: "pages are unpinned", carries: "how many, and whether it was their folder"),
    .init(name: "page_moved_to_workspace", when: "you move a page to another workspace", carries: "nothing"),
    .init(name: "split_view_opened", when: "a page goes to the side", carries: "nothing"),
    .init(name: "mini_window_opened", when: "a mini-window opens", carries: "whether it was for a link from another app"),
    .init(name: "peek_opened", when: "a link opens in Peek", carries: "nothing"),
    .init(name: "favorite_added", when: "a favorite is added", carries: "from a page you added, or new from the picker"),
    .init(name: "favorite_removed", when: "a favorite is removed", carries: "nothing"),
    .init(name: "favorite_opened", when: "you open a favorite, once a day", carries: "nothing"),
    .init(name: "folder_created", when: "a folder or a divider is made", carries: "folder or divider"),
    .init(name: "folder_marked_done", when: "a folder is marked as done", carries: "how many pages it closed"),
    .init(name: "workspace_cleaned_up", when: "you clean up a workspace", carries: "how many pages it closed"),
    .init(name: "focus_mode_changed", when: "Focus mode is entered or left", carries: "on or off"),
    .init(name: "picture_in_picture_used", when: "a video goes to Picture in Picture", carries: "nothing"),
    .init(name: "download_started", when: "a download starts", carries: "nothing"),
    .init(name: "workspace_created", when: "a workspace is made", carries: "private or not"),
    .init(name: "workspace_deleted", when: "a workspace is deleted", carries: "nothing"),
    .init(name: "workspace_archived", when: "a workspace is archived", carries: "nothing"),
    .init(name: "extension_installed", when: "an extension is installed", carries: "nothing, never which"),
    .init(name: "extension_removed", when: "an extension is removed", carries: "nothing, never which"),
    .init(name: "password_saved", when: "Dew saves a password", carries: "nothing, never where"),
    .init(name: "password_filled", when: "Dew fills a password", carries: "nothing, never where"),
    .init(name: "card_filled", when: "Dew fills a saved card", carries: "nothing"),
    .init(name: "suggestion_answered", when: "you take or turn down one of Dew's suggestions", carries: "Dew's name for the suggestion, and taken, not now or never"),
    .init(name: "tweak_added", when: "a tweak is kept", carries: "page, command or rule"),
    .init(name: "encryption_turned_on", when: "you turn on end-to-end encryption for your synced data", carries: "from Settings or the sidebar's card"),
    .init(name: "encryption_finished", when: "a Mac finishes encrypting your synced data after it was turned on", carries: "how many seconds it took"),
    .init(name: "sync_key_joined", when: "a Mac gets your encryption key", carries: "how: iCloud Keychain, another Mac's Allow or the recovery code"),
    .init(name: "agent_active_day", when: "an outside agent uses Dew through the `dew` tool, once a day per agent",
          carries: "the agent (Claude Code, Codex…), or \"app\" for a terminal or script"),
  ]
}

public extension LazySearchAction {
  /// The kind of row, for `lazy_search_used`: a fixed word per case, none of the case's own values.
  var analyticsKind: String {
    switch self {
    case .historyVisit, .historyItem: return "history"
    case .tab: return "page"
    case .workspace: return "workspace"
    case .favorite: return "favorite"
    case .folder: return "folder"
    case .goTo: return "address"
    case .search: return "search"
    case .command: return "command"
    case .optionFilter: return "filter"
    case .reword: return "reword"
    case .omnibox: return "extension"
    case .setUpHindsight: return "hindsight_setup"
    case .askDew, .ask: return "ask_dew"
    case .copyAnswer: return "answer"
    case .setting, .settings: return "setting"
    case .askHelp: return "help"
    case .report: return "report"
    case .enterMode: return "mode"
    case .pasteAndGo: return "paste_and_go"
    case .answerAgent, .stopAgent: return "agent"
    case .suggestion: return "suggestion"
    case .openInApp: return "app"
    }
  }
}
