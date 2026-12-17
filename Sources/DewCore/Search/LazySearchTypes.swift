import Foundation

/// Lazy Search filters.
public enum LazySearchFilter: Equatable, Hashable, Sendable {
  case history, command, ai
  /// Agents mode ("agents" ⇥): every agent seen lately, what it's doing, Stop / Resume.
  case agents
  /// Ask Dew mode ("ask" ⇥): what's typed is a question about the page in front.
  case askDew
  /// One agent (Tab on its row): what's typed answers its question; its page, Stop / Resume.
  case agent(id: String, name: String)
  /// One web app (its name + Tab, or Tab on a page of it): the places you've been in it, its search and actions
  /// (`AppScopes`).
  case app(id: String, name: String)
  case newDocs
  case commandCategory(CommandCategory)
  case omnibox(extensionID: String, name: String)
  /// ★: pages on Shelves, all of them or those of one shelf or folder (`scopeID`, its path for
  /// the chip: "Recipes › Baking").
  case bookmarks(scopeID: String?, path: String?)
  /// Only used by the Website Data manager's profile picker.
  case dataStore(workspaceID: UUID?, name: String)

  public var hasSeparateStructure: Bool {
    if case .omnibox = self { return false }
    return true
  }

  public var description: String {
    switch self {
    case .history: return "history"
    case .command: return "command"
    case .newDocs: return "newDocs"
    case .ai: return "ai"
    case .agents: return "agents"
    case .askDew: return "askDew"
    case .agent(let id, _): return "agent:\(id)"
    case .app(let id, _): return "app:\(id)"
    case .commandCategory(let category): return category.rawValue
    case .omnibox(_, let name): return name
    case .bookmarks: return "bookmarks"
    case .dataStore: return "dataStore"
    }
  }

  public var name: String {
    switch self {
    case .history: return "History"
    case .command: return "Commands"
    case .newDocs: return "New"
    case .ai: return "Reword"
    case .agents: return "Agents"
    case .askDew: return "Ask Dew"
    case .agent(_, let name), .app(_, let name): return name
    case .commandCategory(let category): return category.rawValue
    case .omnibox(_, let name): return name
    case .bookmarks(_, let path): return path ?? "Bookmarks"
    case .dataStore(_, let name): return name
    }
  }

  /// Chip text.
  public var chipName: String {
    switch self {
    case .commandCategory(let category): return category == .webAppActions ? "New" : LazySearchFilter.command.name
    case .command: return LazySearchFilter.command.name
    default: return name
    }
  }

  public var icon: IconSpec? {
    switch self {
    case .history: return .symbol("clock")
    case .command: return .symbol("square.2.stack.3d")
    case .ai, .askDew: return .custom(DewMark.symbol)
    case .agents: return .symbol("cursorarrow.rays")
    case .dataStore: return .symbol("doc.on.doc")
    // ★ Bookmarks: the mode chip shows it before the place's name (one star).
    case .bookmarks: return .symbol("star.fill")
    default: return nil
    }
  }

  public var placeholder: String {
    switch self {
    case .ai: return "Start typing"
    case .agents: return "Search agents"
    case .askDew: return "Ask about this page"
    case .agent(_, let name): return "Reply to \(name)"
    case .app(_, let name): return "Go to a place in \(name)"
    case .history: return "Search history"
    case .command, .commandCategory: return "Search commands"
    case .bookmarks: return "Search bookmarks"  // the chip says which shelf or folder
    default: return ""
    }
  }
}

/// ⌥ Replace / ⇧ Split Screen (⌘ is a row's secondary action, `LazySearchSecondaryAction`).
public struct LazySearchModifiers: OptionSet, Hashable, Sendable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let here = LazySearchModifiers(rawValue: 1 << 1)
  public static let side = LazySearchModifiers(rawValue: 1 << 2)

  /// Modifiers offered by the command bar.
  public static let all: LazySearchModifiers = [.here, .side]
  public static let allCases: [LazySearchModifiers] = [.here, .side]

  public var correspondingFlag: ShortcutModifiers {
    switch self {
    case .here: return .option
    case .side: return .shift
    default: return []
    }
  }

  public var text: String {
    switch self {
    case .here: return "Replace current page"
    // "Side Page", not "Split Screen": the product's name for it.
    case .side: return "in a Side Page"
    default: return ""
    }
  }

  public var shortText: String {
    switch self {
    case .here: return "Replace"
    case .side: return "Side Page"
    default: return ""
    }
  }

  public var symbol: String {
    switch self {
    case .here: return "⌥"
    case .side: return "⇧"
    default: return ""
    }
  }

  /// Modifiers for the currently pressed keyboard modifiers.
  public static func pressed(_ flags: ShortcutModifiers) -> LazySearchModifiers {
    LazySearchModifiers(allCases.filter { flags.contains($0.correspondingFlag) })
  }

  var generators: [LazySearchModifiers] { Self.allCases.filter { contains($0) } }

  /// Action text on the highlighted row: the option's verb, unless two modifiers are active
  /// ("Replace current page in a Side Page").
  public func actionDescription(actionVerb: String? = nil) -> String {
    guard !isEmpty else { return actionVerb ?? "Go" }
    let array = generators
    guard array.count > 1 else { return actionVerb ?? array[0].text }
    return array
      .map { $0 == .side ? $0.text : $0.text.lowercased() }
      .joined(separator: " ")
      .capitalizingFirstLetter()
  }

  public func toggling(_ modifier: LazySearchModifiers, on: Bool) -> LazySearchModifiers {
    on ? union(modifier) : subtracting(modifier)
  }
}

/// ⌘ secondary action on a row.
public enum LazySearchSecondaryAction: String, Sendable, Hashable {
  case duplicate
  /// Agents mode: ⌘⏎ stops an agent (its commands are refused) or resumes a stopped one.
  case stopAgent, resumeAgent
  /// A suggestion's row: ⌘⏎ never suggests its kind again.
  case neverSuggest
}

/// A mode the bar can switch into, by its keyword and Tab or from its row ("Search YouTube ⇥", "Agents ⇥"): a site's
/// own search, or one of the bar's lists (commands, agents, Ask Dew). The field then shows it as a chip; ⌫ on an empty
/// field leaves it.
public enum LazySearchMode: Equatable, Hashable, Sendable {
  case site(SiteSearch)
  case filter(LazySearchFilter)
}

/// The suggestion Dew offers (`Suggestions`), as the bar's quiet row shows it.
public struct LazySearchSuggestion: Sendable, Equatable {
  public var id: String
  public var title: String
  public var detail: String?
  /// What ⏎ does ("Show address").
  public var actionTitle: String
  public var icon: String

  public init(id: String, title: String, detail: String? = nil, actionTitle: String, icon: String) {
    self.id = id; self.title = title; self.detail = detail; self.actionTitle = actionTitle; self.icon = icon
  }
}

/// An agent driving Dew (`dew` from Claude Code, Codex…), as Lazy Search lists it: its question, or what it's on.
public struct LazySearchAgent: Sendable, Equatable {
  public var id: String
  public var name: String
  /// "asks: Which card should I use?", "on Stripe – Payments", "stopped".
  public var status: String
  /// The page its question is on, or the one it's acting on: Enter brings it forward.
  public var tabID: UUID?
  public var isAsking: Bool
  /// Acting on a page now (the empty bar lists it; one idle since is only in Agents mode).
  public var isWorking: Bool
  /// Stopped from Dew (Agents › Stop): its commands are refused until it's resumed.
  public var isStopped: Bool
  /// Its question takes a written reply (else only Done / Can't).
  public var allowsReply = false
  /// Its own logo (an agent's mark), by who it is (its caller key), never by `name`: that's a
  /// session's title or a name an app or agent gives itself. Nil: a plain symbol.
  public var logo: String?
  public init(id: String, name: String, status: String, tabID: UUID?, isAsking: Bool, isWorking: Bool = true, isStopped: Bool = false,
              allowsReply: Bool = false, logo: String? = nil) {
    self.id = id; self.name = name; self.status = status; self.tabID = tabID; self.isAsking = isAsking; self.isWorking = isWorking
    self.isStopped = isStopped; self.allowsReply = allowsReply; self.logo = logo
  }
}
