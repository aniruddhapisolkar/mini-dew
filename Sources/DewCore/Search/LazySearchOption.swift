import Foundation

/// What choosing a Lazy Search row does.
public enum LazySearchAction: Equatable, Sendable {
  case historyVisit(url: URL)
  case historyItem(url: URL, openTabID: UUID?, pendingDeletion: Bool)
  case tab(id: UUID, pendingDeletion: Bool)
  case workspace(UUID)
  /// A favorite of the current workspace's set, offered in ⌥⌘N's bar: shown in a mini-window, as an open page is.
  case favorite(UUID)
  /// A sidebar folder: opens it.
  case folder(UUID)
  case goTo(String)
  case search(query: String)
  case command(CommandID)
  case optionFilter(LazySearchFilter)
  /// Reword filter rows, targeting the split tab when ⇧ was active.
  case reword(prompt: String, inSide: Bool)
  /// `chrome.omnibox` suggestion of an extension.
  case omnibox(extensionID: String, name: String, text: String)
  /// History's row when a search finds nothing and Hindsight is off: Settings, where it's turned on.
  case setUpHindsight
  /// The "Ask Dew" row, under the web's (Go to or Search) and a page to jump to, for whatever is typed: ⏎ sends the
  /// text to Dew Agent.
  case askDew

  /// An answer worked out on the Mac (`LazySearchLocalAnswer`): Copy puts it on the clipboard.
  case copyAnswer(String)
  /// A setting's row (`LazySearchSettings`): `value` is what ⏎ sets it to; nil opens Settings at it. `verb` is the row's
  /// ("Turn off", "Switch to Dark", "Open").
  case setting(key: String, value: String?, verb: String)
  /// Ask Dew's Help about the typed text (how to do something in Dew): Help mode, with the text asked.
  case askHelp
  /// One of the person's reports, by its code (DEW-7K2M): Your reports, open at it.
  case report(String)
  /// Asks Dew about the page in front (the chat panel reads it), as a question typed there would be.
  case ask(query: String)
  /// Switches the bar into a mode: a site's own search, Agents, Ask Dew, Commands ("Search YouTube ⇥").
  case enterMode(LazySearchMode)
  /// Opens a Settings page (Agents mode with no agent yet: AI › Agent access).
  case settings(PreferencesCategory)
  /// Paste and Go: opens the copied link, or searches the copied text.
  case pasteAndGo
  /// One agent's scope: answers its question (Done, with what's typed as the reply; or Can't).
  case answerAgent(id: String, done: Bool, reply: String?)
  /// One agent's scope: stops it (its commands refused) or lets it go on.
  case stopAgent(id: String, stop: Bool)
  /// A row of a web app's scope (`AppScopes`: a place, its search, an action): opened in the app's favorite in this
  /// workspace, else a new page; a place already open in a page here jumps to it (`LazySearchModel.appTarget`).
  case openInApp(url: URL, appID: String)
  /// The suggestion Dew offers (`Suggestions`): takes it.
  case suggestion(id: String)

  /// Action text on the highlighted row.
  public var verb: String {
    switch self {
    // History opens a fresh page, as other browsers' history does.
    case .historyVisit: return "Open"
    case .historyItem(_, let tabID, let pending): return tabID == nil ? "Go" : pending ? "Open" : "Jump"
    case .tab: return "Jump"
    case .workspace: return "Jump"
    case .favorite: return "Jump"
    case .folder: return "Open"
    case .goTo: return "Go"
    case .search: return "Search"
    case .command, .reword: return "Run"
    case .optionFilter: return "Filter"
    case .omnibox(_, let name, _): return name
    case .setUpHindsight: return "Set up"
    case .askDew: return "Ask"
    case .copyAnswer: return "Copy"
    case .setting(_, _, let verb): return verb
    case .askHelp: return "Ask"
    case .report: return "Open"
    case .ask: return "Ask"
    case .enterMode, .settings: return "Open"
    case .pasteAndGo: return "Go"
    case .answerAgent(_, let done, _): return done ? "Reply" : "Can't"
    case .stopAgent(_, let stop): return stop ? "Stop" : "Resume"
    case .openInApp: return "Open"
    case .suggestion: return "Do it"
    }
  }

  /// Analytics-style name.
  public var name: String {
    switch self {
    case .historyVisit: return "historyVisit"
    case .historyItem: return "historyItem"
    case .tab: return "tab"
    case .workspace: return "workspace"
    case .favorite: return "favorite"
    case .folder: return "folder"
    case .goTo: return "goTo"
    case .search: return "search"
    case .command: return "command"
    case .optionFilter: return "optionFilter"
    case .reword: return "command"
    case .omnibox: return "omnibox"
    case .setUpHindsight: return "setUpHindsight"
    case .askDew: return "askDew"
    case .copyAnswer: return "copyAnswer"
    case .setting: return "setting"
    case .askHelp: return "askHelp"
    case .report: return "report"
    case .ask: return "ask"
    case .enterMode: return "enterMode"
    case .settings: return "settings"
    case .pasteAndGo: return "pasteAndGo"
    case .answerAgent: return "answerAgent"
    case .stopAgent: return "stopAgent"
    case .openInApp: return "openInApp"
    case .suggestion: return "suggestion"
    }
  }
}

/// Icon color override of a row.
public enum IconTint: Sendable, Hashable {
  /// Dew Agent purple.
  case dewAgent
}

/// A row of the command bar.
public struct LazySearchOption: Identifiable, Equatable, Sendable {
  public enum Style: Sendable, Equatable {
    /// Result rows: 15 pt keycaps, action text + secondary-action pill when highlighted.
    case standard
    /// Command rows: subtitle prefixed "– ", 18 pt keycaps, no action text.
    case command
    /// History rows: the site after the title (the full address on the highlighted row), the time at the end, and a
    /// box in the icon's place to pick the page (`LazySearchModel.historyPicks`).
    case history
    /// "From pages you read" (Hindsight in the default mode): two lines, the title and site, then the passage around the
    /// words (`LazySearchOption.passage`) with them marked; when it was read at the end.
    case passage
    /// An answer worked out on the Mac (`LazySearchLocalAnswer`): its kind's glyph, what it answers small and muted, and
    /// the answer large and bold at the end, as Spotlight and Raycast show a sum.
    case answer
  }

  /// Stable within a query (section + payload), so highlight and scrolling survive recomputation.
  public var id: String
  public var action: LazySearchAction
  public var secondaryAction: LazySearchSecondaryAction?
  public var title: String
  public var subtitle: String?
  public var subtitleIcon: IconSpec?
  public var icon: IconSpec
  public var iconTint: IconTint?
  public var url: URL?
  public var disabled: Bool
  public var keycaps: [String]?
  public var style: Style
  public var newFeature: Bool
  public var shiftOption: Bool
  /// Command-palette category (command rows).
  public var category: CommandCategory?
  /// Highlight uses the accent color (else `secondary 0.5`).
  public var colorOnHighlight: Bool
  public var priority: CommandPriority?
  public var rightText: String?
  /// The passage of a `.passage` row: the text around the words that found the page.
  public var passage: String?
  /// What VoiceOver reads for the row, when it isn't the title and subtitle (an answer's rates and their day).
  public var spoken: String?
  /// The credit the row's ⓘ opens (an answer's rates, cited), as plain words.
  public var credit: String?
  /// The app's links in `credit` (a license's, where it asks for one): the only links the ⓘ shows.
  public var creditLinks: [LazySearchLocalAnswer.CreditLink] = []
  /// A row of what Hindsight kept (History's "In page text", the bar's "From pages you read"): set where it's built.
  /// It's the person's reading, so `dew ui state` leaves it out and an agent's window screenshot isn't taken over it.
  public var fromHindsight: Bool
  /// What Enter does, said on the highlighted row, when the action's own verb doesn't fit ("Answer" on an agent's
  /// question, not "Jump").
  public var verb: String?
  /// The page's place on Shelves ("Recipes › Baking"): a ★ chip after its title.
  public var shelfPath: String?
  /// ★ Bookmarks' page rows: the saved page it is. Its ✕ (and ⌥⌘⌫, or ⌘⌫ with nothing typed before the caret,
  /// `LazySearchDeleteKey`) takes it off Shelves, not out of history.
  public var shelfItemID: String?
  /// A search engine's query suggestion listed under Search (not the typed Search row itself, and not Dew's daily
  /// `.suggestion` tip). Drawn with the completed suffix emphasized and a quiet "Suggestion" kind label.
  public var isSearchSuggestion: Bool

  public init(id: String, action: LazySearchAction, secondaryAction: LazySearchSecondaryAction? = nil, title: String, subtitle: String? = nil,
              subtitleIcon: IconSpec? = nil, icon: IconSpec, iconTint: IconTint? = nil, url: URL? = nil,
              disabled: Bool = false, keycaps: [String]? = nil, style: Style = .standard, newFeature: Bool = false, shiftOption: Bool = false,
              category: CommandCategory? = nil, colorOnHighlight: Bool = true, priority: CommandPriority? = nil, rightText: String? = nil,
              passage: String? = nil, fromHindsight: Bool = false, shelfPath: String? = nil, spoken: String? = nil,
              credit: String? = nil, isSearchSuggestion: Bool = false) {
    self.id = id; self.action = action; self.secondaryAction = secondaryAction; self.title = title; self.subtitle = subtitle
    self.subtitleIcon = subtitleIcon; self.icon = icon; self.iconTint = iconTint; self.url = url; self.disabled = disabled
    self.keycaps = keycaps; self.style = style; self.newFeature = newFeature; self.shiftOption = shiftOption; self.category = category
    self.colorOnHighlight = colorOnHighlight; self.priority = priority; self.rightText = rightText; self.passage = passage
    self.spoken = spoken; self.credit = credit
    self.fromHindsight = fromHindsight
    self.shelfPath = shelfPath
    self.isSearchSuggestion = isSearchSuggestion
  }


  /// The subtitle `dew ui state` gives: without the "– " command rows start theirs with on screen. (Rows of what
  /// Hindsight kept aren't listed at all: `fromHindsight`.)
  public var stateSubtitle: String? {
    subtitle.map { $0.hasPrefix("– ") ? String($0.dropFirst(2)) : $0 }
  }

  /// A page from history in the results (not an open page, not History's own rows): ⌥⌘⌫ (or ⌘⌫ with nothing typed before
  /// the caret, `LazySearchDeleteKey`) or its ✕ removes it. (A saved
  /// page in ★ Bookmarks is removed from Shelves instead: `shelfItemID`.)
  public var isRemovablePage: Bool {
    guard style != .history, shelfItemID == nil else { return false }
    switch action {
    case .historyItem(_, let openTabID, _): return openTabID == nil
    case .historyVisit: return true
    default: return false
    }
  }

  /// An open page's row (not History's, not one already closing): its ✕ closes it.
  public var isClosablePage: Bool { closableTabID != nil }

  /// The open page a row's ✕ closes: a page's own row, or a result that leads to an open page.
  public var closableTabID: UUID? {
    guard style != .history, shelfItemID == nil else { return nil }
    switch action {
    case .tab(let id, false): return id
    case .historyItem(_, let id?, false): return id
    default: return nil
    }
  }

  /// The web app this row's page belongs to (the favorite catalog's), whose places Tab lists.
  public var appScope: FavoriteCatalog.App? {
    switch action {
    case .historyItem, .historyVisit, .tab, .goTo, .favorite: return AppScopes.app(for: url)
    default: return nil
    }
  }

  /// An agent's row ("…|agent:<id>"): the agent it stands for.
  public var agentID: String? {
    guard let range = id.range(of: "|agent:") else { return nil }
    return String(id[range.upperBound...])
  }

  /// A place's row in a web app's scope (`appScopeSections`), not its search or an action: only a place jumps to a page
  /// that already shows it.
  public var isAppPlace: Bool {
    if case .openInApp = action { return id.contains("|place:") }
    return false
  }

  /// Modifiers a row accepts.
  public func allowedModifiers(hasTargetTab: Bool) -> LazySearchModifiers {
    switch action {
    // No Replace in History: ⇧ opens in Split Screen, else a new page.
    case .historyVisit: return [.side]
    case .historyItem, .tab, .search, .goTo, .omnibox, .pasteAndGo, .openInApp: return .all
    case .workspace, .favorite, .folder, .setUpHindsight, .copyAnswer, .setting, .askHelp, .report, .ask, .enterMode, .settings,
         .answerAgent, .stopAgent, .suggestion: return []
    case .command, .reword, .askDew: return [.side]
    case .optionFilter(let filter): return filter == .ai ? [] : [.side]
    }
  }
}

public struct LazySearchSection: Identifiable, Equatable, Sendable {
  public var id: String { title.isEmpty ? "untitled-\(options.first?.id ?? "")" : title }
  public var title: String
  public var options: [LazySearchOption]
  public init(title: String, options: [LazySearchOption]) { self.title = title; self.options = options }
}

/// Text → URL for "Go to" / "Search".
public enum SearchNavigation {
  public static func url(for text: String, engine: SearchEngine, forceSearch: Bool) -> URL? {
    // Spaces or a line break around a pasted address ("example.com ") don't make it a search.
    let search = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if URL.isWebsite(search) && !forceSearch { return website(search) }
    // A local path, used as is.
    if URL.isLocalPath(search) { return URL(string: search) }
    return engine.searchURL(for: search)
  }

  /// Where "Go to" takes `text` rather than searching it: a website (`http://` added when it has no scheme) or a local
  /// path; nil for words.
  public static func address(for text: String) -> URL? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if URL.isWebsite(text) { return website(text) }
    return URL.isLocalPath(text) ? URL(string: text) : nil
  }

  private static func website(_ text: String) -> URL? {
    // `host:port` reads as a scheme (`example.com:8080/a`) or doesn't parse (`127.0.0.1:8765/a`): it has none.
    let scheme = URL.isHostWithPort(text) ? nil : URL(string: text)?.scheme
    return URL(string: scheme == nil ? "http://\(text)" : text)
  }

  /// A link pasted from the clipboard ("Paste Link into Folder"): one web address, nothing else; nil for any other text.
  public static func link(fromPasted text: String) -> URL? {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !text.contains(where: \.isWhitespace), URL.isWebsite(text) else { return nil }
    if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
      return (scheme == "http" || scheme == "https") && url.host() != nil ? url : nil
    }
    return URL(string: "https://\(text)")
  }
}
