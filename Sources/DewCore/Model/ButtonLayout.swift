import Foundation

/// "Your buttons": which buttons the top bar's right-hand cluster, the title bar (the
/// page's title pill) and the sidebar's top row (after the window's buttons)
/// show, in what order. The person adds a button for any command-bar command (up to `maxOwnButtons(in:)` in each place),
/// hides built-in ones, moves any of them along or between the places, and puts a space between two buttons to group
/// them, by hand (in the bars themselves: "Customize Buttons") or, later, through a tweak, which sets this
/// same value. Back and forward stay at the title bar's left, the sidebar button at the sidebar row's left: the sidebar
/// can always be brought back.
///
/// Removing a button never removes its command or its shortcut. The buttons that only show when they apply (Picture in
/// Picture, passwords, translate) aren't in the layout: they keep coming and going as before, next to Copy link
/// (`TitlePill`). A button in the layout can still be hidden by a rule: downloads with no downloads, a command whose row
/// the command bar doesn't offer now (Ask Dew stays with AI off: it opens Settings › AI). Hidden by a rule isn't
/// removed: the button comes back when the rule allows it. A command that can't run here (one of the person's own
/// that's off, for another workspace, or an AI one with Ask Dew off) doesn't count toward `maxOwnButtons` either.
///
/// Two more places in the sidebar take buttons through Dew Agent and `dew buttons` only: its bottom row (All workspaces, the
/// recent workspace, Dew's own workspaces and New) and the row above the pages (Tidy and Clear). So does every page's
/// row (`Place.pageRow`): its ⋯, pin and ✓ hide and move along it, and it takes up to 2 of the person's own, each a
/// command that acts on one page (`PageCommands`), run on that row's page. Three parts of the sidebar that aren't rows
/// of buttons, the favorites' Add box, the New Page row and a page row's "double-click to rename", can be hidden the
/// same way (`Part`). Customize Buttons edits the three bars only (`Place.bars`).
///
/// Stored as a list of tokens per place plus the built-ins the person removed (`removed`), so a built-in a later build
/// adds shows up in its default place instead of reading as removed, and tokens and lists this build doesn't know (a
/// newer build's, synced from another Mac) are kept as they are and not drawn.
public struct ButtonLayout: Hashable, Sendable {
  public enum Place: String, CaseIterable, Sendable {
    // In this order a built-in found in two places stays in the first.
    case topBar, titleBar, sidebar
    /// The sidebar's bottom row (with the workspace row): All workspaces at its left, New at its right, Dew's own
    /// workspaces and the person's buttons between them.
    case sidebarBottom
    /// The row above the pages: the hairline, then the person's buttons, Tidy and Clear.
    case sidebarActions
    /// Every page's row, Main and Side sections alike: at the pill's end ⋯ (the page's menu), the pin and ✓, and the
    /// person's own, shown on hover; the buttons that come with a page's state (its speaker, a screen share, the way
    /// back from a mini-window) after them, never in the layout.
    case pageRow

    /// The places Customize Buttons shows and edits: the sidebar's other two are Dew Agent's and `dew buttons`' only.
    public static let bars: [Place] = [.topBar, .titleBar, .sidebar]

    /// Whether a command's button here and one in `other` are the same button: a command is on one bar at most, and on
    /// page rows once, so it can be on a bar and on every page's row too (Duplicate page in the title bar and on rows).
    public func sharesButtons(with other: Place) -> Bool { (self == .pageRow) == (other == .pageRow) }

    public var title: String {
      switch self {
      case .topBar: return "Top bar"
      case .titleBar: return "Title bar"
      case .sidebar: return "Sidebar"
      case .sidebarBottom: return "Bottom of the sidebar"
      case .sidebarActions: return "Above your pages"
      case .pageRow: return "Page rows"
      }
    }
  }

  public enum BuiltIn: String, CaseIterable, Sendable {
    case focusMode
    /// Ask Dew's key. A layout stored before Dew Agent's rename has it under an earlier token (`renamedToken`).
    case dewAgent
    case downloads, splitScreen
    /// Back and forward, at the title bar's left (never moved: the others are at its right).
    case backForward
    /// Shown at rest, in either bar.
    case reload
    case copyLink
    /// Shows and hides the sidebar, at the sidebar row's left (never moved or hidden: the sidebar could be lost).
    case sidebarToggle
    /// The sidebar's bottom row: All workspaces (its left corner), the recent workspace (the way back to the last one,
    /// `AppState.recentWorkspace`, disabled while there's none), Dew's own workspaces (in `Workspace.specialRank`'s order) and New
    /// (its right corner, the create menu).
    case allWorkspaces, recentWorkspace, junkDrawer, agentHub, create
    /// The row above the pages.
    case tidy, clear
    /// A page's row: ⋯ (its menu, also on a right-click), the pin (Pin page and Unpin page, and a pinned page's mark),
    /// ✓ (Mark as done; ⌘W and a middle click still close).
    case pageMenu, pagePin, pageDone

    /// Where it is by default (and goes back to when put back). The sidebar's row: the sidebar button and Ask Dew.
    public var defaultPlace: Place {
      switch self {
      case .focusMode, .downloads, .splitScreen: return .topBar
      case .backForward, .reload, .copyLink: return .titleBar
      case .sidebarToggle, .dewAgent: return .sidebar
      case .allWorkspaces, .junkDrawer, .agentHub, .recentWorkspace, .create: return .sidebarBottom
      case .tidy, .clear: return .sidebarActions
      case .pageMenu, .pagePin, .pageDone: return .pageRow
      }
    }

    /// Back and forward stay at the title bar's left, the sidebar button at the sidebar row's left, All workspaces and
    /// New in the bottom row's corners, a page row's ⋯ where it is (`holdsItsPlace`); the others move along their place,
    /// and the bars' own into any place.
    public var movable: Bool {
      switch self {
      case .backForward, .sidebarToggle, .allWorkspaces, .create, .pageMenu: return false
      default: return true
      }
    }

    /// Doesn't move, but isn't at its place's start or end either: a page row's ⋯ stays where it is while the others
    /// (and the person's own) are placed before or after it. It hides, and comes back where it goes by default.
    public var holdsItsPlace: Bool { self == .pageMenu }

    /// New: at its place's end (the bottom row's right corner); the others that don't move at its start (but the one
    /// that holds its place, `holdsItsPlace`).
    public var endsPlace: Bool { self == .create }

    /// Fixed at its place's start: drawn there whatever its place in the list.
    var leadsPlace: Bool { !movable && !endsPlace && !holdsItsPlace }

    /// Dew's own workspaces, Tidy and Clear, and a page row's own stay in their own row (they're that row's: a
    /// workspace's button, the line's actions, the page's); they move along it and hide.
    public var staysHome: Bool {
      switch self {
      case .junkDrawer, .agentHub, .recentWorkspace, .tidy, .clear, .pagePin, .pageDone: return true
      default: return !movable
      }
    }

    /// The sidebar button can't be hidden (nothing else shows a hidden docked sidebar with the mouse).
    public var removable: Bool { self != .sidebarToggle }

    /// Its name in anchor ids (`topbar.…`): the raw value.
    public var anchorName: String { rawValue }

    public var title: String {
      switch self {
      case .focusMode: return "Focus mode"
      case .dewAgent: return "Ask Dew"
      case .downloads: return "Downloads"
      case .splitScreen: return "Side page"
      case .backForward: return "Back and forward"
      case .reload: return "Reload"
      case .copyLink: return "Copy link"
      case .sidebarToggle: return "Sidebar"
      case .allWorkspaces: return "All workspaces"
      case .junkDrawer: return Workspace.quickTitle
      case .agentHub: return Workspace.agentsTitle
      case .recentWorkspace: return "Recent workspace"
      case .create: return "New"
      case .tidy: return "Tidy"
      case .clear: return "Clear"
      case .pageMenu: return "Page options"
      case .pagePin: return "Pin"
      case .pageDone: return "Mark as done"
      }
    }

    /// Its glyph in the editor.
    public var icon: IconSpec {
      switch self {
      case .focusMode: return .symbol("circle.circle")
      case .dewAgent: return .custom(DewMark.symbol)
      case .downloads: return .symbol("arrow.down.circle")
      case .splitScreen: return .symbol("rectangle.split.2x1")
      case .backForward: return .symbol("arrow.left")
      case .reload: return .symbol("arrow.clockwise")
      case .copyLink: return .symbol("link")
      case .sidebarToggle: return .symbol("sidebar.left")
      case .allWorkspaces: return .symbol("square.grid.2x2")
      case .junkDrawer: return .symbol("tray")
      case .agentHub: return .symbol("bubble.left.and.bubble.right")
      case .recentWorkspace: return .symbol("rectangle.stack")
      case .create: return .symbol("plus")
      case .tidy: return .symbol("wand.and.stars")
      case .clear: return .symbol("tornado")
      case .pageMenu: return .symbol("ellipsis")
      case .pagePin: return .symbol("dew.pin.fill")
      case .pageDone: return .symbol("checkmark")
      }
    }

    /// The command it runs (away from its own place, and from a "…" list) and whose shortcut it shows.
    public var command: CommandID {
      switch self {
      case .focusMode: return .focusMode
      case .dewAgent: return .toggleAssistant
      case .downloads: return .toggleDownloadsManager
      case .splitScreen: return .toggleRightPanel
      case .backForward: return .goBack
      case .reload: return .reloadPage
      case .copyLink: return .copyLinkMainPage
      case .sidebarToggle: return .toggleLeftPanel
      case .allWorkspaces, .junkDrawer, .agentHub, .recentWorkspace: return .showAllWorkspaces
      case .create: return .createWorkspace
      case .tidy: return .tidyWorkspace
      case .clear: return .clearWorkspace
      case .pageMenu: return Self.pageMenuCommand
      case .pagePin: return .togglePinPage
      case .pageDone: return .doneMainPage
      }
    }

    /// ⋯ opens its page's menu, which no command does: an id nothing registers, so it has no keys and takes no icon.
    static let pageMenuCommand = CommandID("pageRow.options")

    /// The command a page row's own button runs that can be a button of the person's elsewhere ("Mark as done stays on
    /// every page's row; Mark page as done can be a button there"): nil for ⋯.
    public var pageCommand: CommandID? {
      switch self {
      case .pagePin: return .pinMainPage
      case .pageDone: return .doneMainPage
      default: return nil
      }
    }

    /// Dew's own workspace whose button it is (`Workspace.specialRank`): nil, not one (the recent workspace's is whichever
    /// the person was in last).
    public var specialRank: Int? {
      switch self {
      case .junkDrawer: return 1
      case .agentHub: return 2
      default: return nil
      }
    }
  }

  /// A part of the sidebar that isn't a row of buttons, which the person can hide (kept in `removed` by name, so an older
  /// build keeps it as a newer build's name).
  public enum Part: String, CaseIterable, Sendable {
    /// The favorites' "+" after the tiles (with none, nothing shows there until a page is dragged).
    case addFavorites
    /// The New Page row at the end of the pages (and the strip's New Page, with the sidebar at the top or bottom).
    case newPageRow
    /// "double-click to rename" under the title of the active page's row, while its page has no name of its own.
    case renameHint

    public var title: String {
      switch self {
      case .addFavorites: return "Add favorites"
      case .newPageRow: return "New Page row"
      case .renameHint: return "Rename hint"
      }
    }

    /// In a sentence: "Hide the New Page row?".
    public var phrase: String {
      switch self {
      case .addFavorites: return "the Add favorites button"
      case .newPageRow: return "the New Page row"
      case .renameHint: return "the rename hint"
      }
    }
  }

  /// One button in a place.
  public enum Item: Hashable, Sendable {
    case builtIn(BuiltIn)
    /// A command-bar command, by its id (`CommandID`): its row's icon and title, its shortcut in the tooltip.
    case command(CommandID)
    /// A gap about a button wide, between two buttons (as many as wanted): groups them. Numbered so each one in the
    /// layout is its own (renumbered in order after every change); `Item.newSpace` is one not placed yet.
    case space(Int)
    /// A token this build doesn't know (a newer build's): kept, not drawn.
    case unknown(String)

    public static let commandPrefix = "command:"
    static let spaceToken = "space"
    /// The panel's Space, dragged in: not in the layout yet.
    public static let newSpace = Item.space(-1)

    public var token: String {
      switch self {
      case .builtIn(let b): return b.rawValue
      case .command(let id): return Self.commandPrefix + id.rawValue
      case .space: return Self.spaceToken
      case .unknown(let s): return s
      }
    }

    /// A name for views and frames, distinct for each space.
    public var id: String {
      if case .space(let n) = self { return "\(Self.spaceToken)\(n)" }
      return token
    }

    public var isSpace: Bool {
      if case .space = self { return true }
      return false
    }

    public init(token: String) {
      if token == Self.spaceToken {
        self = .space(0)
      } else if let b = BuiltIn(rawValue: token) {
        self = .builtIn(b)
      } else if token.hasPrefix(Self.commandPrefix), token.count > Self.commandPrefix.count {
        self = .command(CommandID(String(token.dropFirst(Self.commandPrefix.count))))
      } else {
        self = .unknown(token)
      }
    }

    /// What the button runs from a list (the "…" of `ButtonFit`): a built-in's command, or the person's own.
    public var command: CommandID? {
      switch self {
      case .builtIn(let b): return b.command
      case .command(let id): return id
      case .space, .unknown: return nil
      }
    }

    /// A command the person added; `maxOwnButtons` counts these (the ones that can run here: `Counting`) when one is
    /// added or moved. Not a built-in, a space, or a newer build's token (kept as it is, never counted or cut: this build
    /// doesn't know what it is).
    public var isOwn: Bool {
      if case .command = self { return true }
      return false
    }
  }

  /// Buttons the person may add to each bar: up to 4 in each.
  public static let maxOwnButtons = 4
  /// The sidebar's row shares its width with the window's buttons and the sidebar's own (about 75 pt left at the
  /// sidebar's narrowest): 3 of the person's own, the rest folding into its "…" when it's narrow.
  public static let maxOwnSidebarButtons = 3

  /// The sidebar's bottom row and the row above the pages: 3 of the person's own each (the narrowest sidebar folds them
  /// into a "…").
  public static let maxOwnSidebarRowButtons = 3

  /// A page row: 2 of the person's own, beside ⋯, the pin and ✓ and the page's title (a narrow row folds them into ⋯'s
  /// menu).
  public static let maxOwnPageRowButtons = 2

  public static func maxOwnButtons(in place: Place) -> Int {
    switch place {
    case .topBar, .titleBar: return maxOwnButtons
    case .sidebar: return maxOwnSidebarButtons
    case .sidebarBottom, .sidebarActions: return maxOwnSidebarRowButtons
    case .pageRow: return maxOwnPageRowButtons
    }
  }

  /// Whether one of the person's commands can be a button in `place`: on a page row, only one that acts on one page
  /// (`PageCommands`), which runs on that row's page; anywhere else, any.
  public typealias ActsOnPage = (CommandID) -> Bool

  /// What the side page's title pill shows of the title bar in split screen: the person's own that act on one page, in
  /// their order, each run on the side page. The built-ins moved there, the window's commands and spaces stay on the main
  /// page's pill; the top bar's buttons are one set for both.
  public func sidePillCommands(actsOnPage: ActsOnPage = { PageCommands.acts($0) }) -> [CommandID] {
    titleBar.compactMap { if case .command(let id) = $0, actsOnPage(id) { id } else { nil } }
  }

  /// Built-ins this place doesn't have (an earlier dev build put the clean-up and the Command Line in the sidebar's
  /// row; Clear is on the workspace's row now and ⌘ in Lazy Search; Lazy Search's own button went on 2026-12-05, as
  /// almost nobody clicked it: New Page opens it), and the person's own buttons for commands that are gone (Snooze,
  /// Reminders): dropped as a layout is read, never kept as a newer build's token or put back.
  static let retiredTokens: Set<String> = ["cleanUp", "commandLine", "lazySearch", "command:snoozeMainPage", "command:snoozeSidePage",
                                           "command:toggleSnoozedTabs", "command:createTodoMain", "command:createTodoSide",
                                           "command:toggleTodos"]

  /// Names a build before the recent workspace's button used: External links' button (gone with External links) is the
  /// recent workspace's in that slot, and "Add pinned pages" is "Add favorites".
  static let renamedTokens: [String: String] = ["externalLinks": "recentWorkspace", "addPinnedPages": "addFavorites"]

  /// A stored token under its name now: `renamedTokens`, and Ask Dew's from before Dew Agent's rename, known by its
  /// digest (`earlierAgentID`: `EarlierNames.agentID`).
  static func renamedToken(_ token: String, earlierAgentID: String = EarlierNames.agentID) -> String {
    if let now = renamedTokens[token] { return now }
    return EarlierNames.matches(token, earlierAgentID) ? BuiltIn.dewAgent.rawValue : token
  }

  /// Which of the person's own buttons count toward `maxOwnButtons`: the ones whose command can run here. One that's off,
  /// for another workspace, or an AI one with Ask Dew off is hidden and doesn't take a place.
  public typealias Counting = (CommandID) -> Bool

  /// Why a button can't go where it was dropped.
  public enum Refusal: Equatable, Sendable {
    /// That place has `maxOwnButtons(in:)` of the person's own already.
    case full(Place)
    /// Back and forward stay at the title bar's left, the sidebar button at the sidebar row's left, All workspaces and
    /// New in the bottom row's corners.
    case fixed(BuiltIn)
    /// Dew's own workspaces, Tidy and Clear stay in their own row.
    case home(BuiltIn)
    /// A space goes between two buttons: not first, last, or next to another space.
    case edge
    /// A command's button is on one bar at most, and on page rows once (`Place.sharesButtons`): it's in that one already.
    case already(Place)
    /// A page row takes only commands that act on one page (`PageCommands`): this one acts on the window or a workspace.
    case notOnePage(CommandID)
    /// A page row has no room for a space.
    case noSpace(Place)
  }

  public private(set) var topBar: [Item]
  public private(set) var titleBar: [Item]
  public private(set) var sidebar: [Item]
  public private(set) var sidebarBottom: [Item]
  public private(set) var sidebarActions: [Item]
  public private(set) var pageRow: [Item]
  /// Built-ins the person took away, by raw value (a newer build's names kept as they are).
  public private(set) var removed: [String]
  /// Lists a newer build stores that this one doesn't know: kept as they are.
  public private(set) var otherLists: [String: [String]] = [:]
  /// The person's icon for a command (`CommandIcon`, `CommandIcons`): every button for it, in any place, and its rows
  /// show it. Not a place's: a reset of the places keeps them (`resettingPlaces`).
  public private(set) var icons: [CommandID: CommandIcon] = [:]
  /// Lines of the stored `icons` list this build can't read (no command id): kept as they are.
  private var otherIconLines: [String] = []
  /// The most icons kept, and the longest line (`<command id> <token>`): the synced record stays small.
  public static let maxIcons = 64
  public static let maxIconLineBytes = 200

  /// The default buttons: focus mode, downloads, side page; back / forward, reload, copy link; the sidebar button and
  /// Ask Dew Agent.
  public static let standard = ButtonLayout(topBar: defaults(.topBar), titleBar: defaults(.titleBar) + [.command(.savePage)],
                                            sidebar: defaults(.sidebar) + [.command(.showShelves)],
                                            sidebarBottom: defaults(.sidebarBottom), sidebarActions: defaults(.sidebarActions),
                                            pageRow: defaults(.pageRow), removed: [])

  private static func defaults(_ place: Place) -> [Item] { BuiltIn.allCases.filter { $0.defaultPlace == place }.map(Item.builtIn) }

  /// A place empty: its built-ins in their default order (a layout from before it was a place).
  public init(topBar: [Item], titleBar: [Item], sidebar: [Item] = [], sidebarBottom: [Item] = [], sidebarActions: [Item] = [],
              pageRow: [Item] = [], removed: [String] = []) {
    self.topBar = topBar
    self.titleBar = titleBar
    self.sidebar = sidebar
    self.sidebarBottom = sidebarBottom
    self.sidebarActions = sidebarActions
    self.pageRow = pageRow
    self.removed = removed
    normalize()
  }

  public func items(_ place: Place) -> [Item] {
    switch place {
    case .topBar: return topBar
    case .titleBar: return titleBar
    case .sidebar: return sidebar
    case .sidebarBottom: return sidebarBottom
    case .sidebarActions: return sidebarActions
    case .pageRow: return pageRow
    }
  }

  /// Whether a built-in is out, in any place.
  public func contains(_ builtIn: BuiltIn) -> Bool { place(of: builtIn) != nil }

  /// The place a built-in is in; nil, hidden.
  public func place(of builtIn: BuiltIn) -> Place? { Place.allCases.first { items($0).contains(.builtIn(builtIn)) } }

  /// The person's own buttons in `place` that take a place (`counting`).
  public func ownCount(_ place: Place, counting: Counting = { _ in true }) -> Int {
    items(place).filter { if case .command(let id) = $0 { return counting(id) } else { return false } }.count
  }

  public func canAdd(to place: Place, counting: Counting = { _ in true }) -> Bool {
    ownCount(place, counting: counting) < Self.maxOwnButtons(in: place)
  }

  /// The built-ins the person hid (the panel's Hidden), to put back.
  public var hiddenBuiltIns: [BuiltIn] { BuiltIn.allCases.filter { removed.contains($0.rawValue) } }

  /// The parts of the sidebar the person hid.
  public var hiddenParts: [Part] { Part.allCases.filter { removed.contains($0.rawValue) } }

  public func hides(_ part: Part) -> Bool { removed.contains(part.rawValue) }

  /// Hides or shows a part of the sidebar.
  public mutating func set(_ part: Part, hidden: Bool) {
    removed.removeAll { $0 == part.rawValue }
    if hidden { removed.append(part.rawValue) }
  }

  public var isStandard: Bool { self == Self.standard }

  // MARK: Changes

  /// Adds a command's button at the end of a place; false when it's full or the command is already there.
  @discardableResult
  public mutating func add(_ command: CommandID, to place: Place, counting: Counting = { _ in true },
                           actsOnPage: ActsOnPage = { PageCommands.acts($0) }) -> Bool {
    let item = Item.command(command)
    // Once among the bars, and once on page rows (`Place.sharesButtons`).
    guard canAdd(to: place, counting: counting), place != .pageRow || actsOnPage(command),
          !Place.allCases.contains(where: { $0.sharesButtons(with: place) && items($0).contains(item) }) else { return false }
    update(place) { $0.append(item) }
    return true
  }

  /// A command's buttons, wherever they are, and its icon (its tweak was deleted: `BrowserLibrary.removeTweak`).
  public mutating func removeCommand(_ command: CommandID) {
    icons[command] = nil
    for place in Place.allCases { update(place) { $0.removeAll { $0 == .command(command) } } }
    normalize()
  }

  /// `command`'s icon (nil: Dew's own). False when it can't be kept: a new one past `maxIcons`, or a line past
  /// `maxIconLineBytes`.
  @discardableResult
  public mutating func setIcon(_ icon: CommandIcon?, for command: CommandID) -> Bool {
    guard let icon else { icons[command] = nil; return true }
    guard icons[command] != nil || icons.count < Self.maxIcons, Self.iconLine(command, icon).utf8.count <= Self.maxIconLineBytes else { return false }
    icons[command] = icon
    return true
  }

  /// Dew's own icons for every command (the places as they are).
  public mutating func resetIcons() {
    icons = [:]
    otherIconLines = []
  }

  /// The places as Dew has them, the person's icons kept (Customize Buttons' Reset to default, `dew buttons reset`).
  public var resettingPlaces: ButtonLayout {
    var layout = Self.standard
    layout.icons = icons
    layout.otherIconLines = otherIconLines
    return layout
  }

  /// Whether the places are Dew's own (whatever the icons).
  public var placesAreStandard: Bool { self == resettingPlaces }

  static func iconLine(_ command: CommandID, _ icon: CommandIcon) -> String { "\(command.rawValue) \(icon.token)" }

  /// Puts a removed built-in back in its default place.
  public mutating func restore(_ builtIn: BuiltIn) {
    removed.removeAll { $0 == builtIn.rawValue }
    normalize()
  }

  public mutating func remove(_ item: Item, from place: Place) {
    if case .builtIn(let b) = item, !b.removable { return }
    update(place) { $0.removeAll { $0 == item } }
    if case .builtIn(let b) = item, !removed.contains(b.rawValue) { removed.append(b.rawValue) }
    normalize()
  }

  /// Moves `item` into `place`, just before `before` (nil: at the end), from wherever it was (another place, the same
  /// one, or hidden; a space from the panel is `Item.newSpace`). A command dropped where it already is just moves;
  /// one moved from another place leaves it. Nil when done; else why it can't go there, and nothing changes.
  @discardableResult
  public mutating func place(_ item: Item, in place: Place, before: Item? = nil, from source: Place? = nil,
                             counting: Counting = { _ in true }, actsOnPage: ActsOnPage = { PageCommands.acts($0) }) -> Refusal? {
    if case .builtIn(let b) = item, !b.movable { return .fixed(b) }
    if case .builtIn(let b) = item, b.staysHome, place != b.defaultPlace { return .home(b) }
    if case .command(let id) = item, place == .pageRow, !actsOnPage(id) { return .notOnePage(id) }
    // Another place's built-in on a page row: its command is the person's own there (`applying`), never the built-in.
    if case .builtIn(let b) = item, place == .pageRow, b.defaultPlace != .pageRow { return .notOnePage(b.command) }
    if item.isSpace, place == .pageRow { return .noSpace(place) }
    // Added from outside the places (the editor's panel) while it's in one already: one button per command among the
    // bars, and one on page rows (a command can be on a bar and on every page's row, `sharesButtons`).
    if item.isOwn, source == nil,
       let other = Place.allCases.first(where: { $0 != place && $0.sharesButtons(with: place) && items($0).contains(item) }) {
      return .already(other)
    }
    if case .command(let id) = item, counting(id), !items(place).contains(item), !canAdd(to: place, counting: counting) {
      return .full(place)
    }
    if item.isSpace {
      // Between two buttons: not at either end of the place's movable ones, nor next to another space.
      let list = items(place).filter { $0 != item }
      let index = before.flatMap { list.firstIndex(of: $0) } ?? list.endIndex
      var first = list.firstIndex { !Self.isFixed($0) } ?? list.endIndex
      // In the title bar the right-hand side starts with copy link (`copyLinkFirst`): a space goes after it.
      if place == .titleBar, let copy = list.firstIndex(of: .builtIn(.copyLink)) { first = max(first, copy) }
      if index <= first || index >= list.endIndex || list[index].isSpace || list[index - 1].isSpace { return .edge }
    }
    if let source, source != place { update(source) { $0.removeAll { $0 == item } } }
    if case .builtIn(let b) = item { removed.removeAll { $0 == b.rawValue } }
    // A built-in in one place; a command in one bar, and on page rows once.
    if !item.isSpace {
      for other in Place.allCases where !item.isOwn || other.sharesButtons(with: place) { update(other) { $0.removeAll { $0 == item } } }
    }
    update(place) { list in
      list.removeAll { $0 == item }
      let index = before.flatMap { list.firstIndex(of: $0) } ?? list.endIndex
      list.insert(item, at: index)
    }
    normalize()
    return nil
  }

  /// One step along its place, for VoiceOver's Move left / Move right (the fixed buttons and a newer build's tokens are
  /// stepped over); false at the place's end.
  @discardableResult
  public mutating func step(_ item: Item, in place: Place, by delta: Int) -> Bool {
    let listed = items(place).filter { if case .unknown = $0 { return false }; return !Self.isFixed($0) }
    guard let i = listed.firstIndex(of: item), listed.indices.contains(i + delta) else { return false }
    let before: Item? = delta < 0 ? listed[i - 1] : (listed.indices.contains(i + 2) ? listed[i + 2] : nil)
    return self.place(item, in: place, before: before) == nil
  }

  private mutating func update(_ place: Place, _ change: (inout [Item]) -> Void) {
    switch place {
    case .topBar: change(&topBar)
    case .titleBar: change(&titleBar)
    case .sidebar: change(&sidebar)
    case .sidebarBottom: change(&sidebarBottom)
    case .sidebarActions: change(&sidebarActions)
    case .pageRow: change(&pageRow)
    }
  }

  /// Back and forward, and the sidebar button: drawn at their place's left whatever their place in the list. (A page
  /// row's ⋯ doesn't move either, but it's among the others, `holdsItsPlace`.)
  static func isFixed(_ item: Item) -> Bool {
    if case .builtIn(let b) = item { return b.leadsPlace }
    return false
  }

  /// One of each per place, each built-in in one place only (the first's copy wins, `Place`'s order) and the fixed ones
  /// in their own place only, first; removed ones out (never the sidebar button), missing ones (neither out nor removed:
  /// a built-in this layout predates) back in their default place, unless a newer build keeps it in a list of its own
  /// (`otherLists`). In the title bar, copy link before everything but back and forward and reload (`copyLinkFirst`).
  /// Spaces only between two buttons (`spacedOut`), numbered in order. Nothing else is cut: the limits
  /// (`maxOwnButtons(in:)`) hold when a button is added or moved (`add`, `place`), so a layout another build or a tweak
  /// wrote, with more of the person's own or a newer build's tokens, is kept as it is and goes back up as it came.
  private mutating func normalize() {
    var removedSet = Set<String>()
    removed = removed.filter { BuiltIn(rawValue: $0)?.removable != false && !Self.retiredTokens.contains($0) && removedSet.insert($0).inserted }
    numberSpaces()
    var placed = Set(otherLists.values.joined().compactMap { BuiltIn(rawValue: $0) }.filter(\.removable))
    // A command's button in one bar only (the first's copy wins, as a built-in's), and on page rows once.
    var commands: [Bool: Set<CommandID>] = [:]
    for place in Place.allCases {
      var seen = Set<Item>()
      let list = items(place).filter { item in
        guard seen.insert(item).inserted else { return false }
        switch item {
        case .builtIn(let b):
          guard !removedSet.contains(b.rawValue), !b.staysHome || place == b.defaultPlace else { return false }
          return placed.insert(b).inserted
        case .command(let id):
          return commands[place == .pageRow, default: []].insert(id).inserted
        case .space, .unknown:
          return true
        }
      }
      update(place) { $0 = list }
    }
    for place in Place.allCases {
      var list = items(place)
      let defaults = BuiltIn.allCases.filter { $0.defaultPlace == place }
      for (index, b) in defaults.enumerated() where !removedSet.contains(b.rawValue) && !placed.contains(b) {
        // After the nearest built-in that comes before it by default, else first.
        let previous = defaults[..<index].reversed().compactMap { p in list.firstIndex(of: .builtIn(p)) }.first
        list.insert(.builtIn(b), at: previous.map { $0 + 1 } ?? 0)
      }
      for fixed in BuiltIn.allCases where fixed.leadsPlace {
        if let i = list.firstIndex(of: .builtIn(fixed)), i != 0 { list.insert(list.remove(at: i), at: 0) }
      }
      for fixed in BuiltIn.allCases where fixed.endsPlace {
        if let i = list.firstIndex(of: .builtIn(fixed)), i != list.count - 1 { list.append(list.remove(at: i)) }
      }
      if place == .titleBar { list = Self.copyLinkFirst(list) }
      update(place) { $0 = Self.spacedOut(list) }
    }
    numberSpaces()
  }

  /// The title bar's right-hand side starts with copy link: it sits inside the title's plate, at its end, and the
  /// person's own buttons and the built-ins moved here come after it. Anything but back and forward and reload put
  /// before it (moved there, or a layout stored before this) comes right after it, in its order.
  static func copyLinkFirst(_ list: [Item]) -> [Item] {
    guard let copy = list.firstIndex(of: .builtIn(.copyLink)) else { return list }
    let leading: Set<Item> = [.builtIn(.backForward), .builtIn(.reload)]
    let ahead = list[..<copy]
    guard ahead.contains(where: { !leading.contains($0) }) else { return list }
    return ahead.filter { leading.contains($0) } + [list[copy]] + ahead.filter { !leading.contains($0) } + list[(copy + 1)...]
  }

  /// Each space its own number, in order through the places.
  private mutating func numberSpaces() {
    var spaces = 0
    for place in Place.allCases {
      update(place) { list in
        list = list.map { item in
          guard item.isSpace else { return item }
          defer { spaces += 1 }
          return .space(spaces)
        }
      }
    }
  }

  /// `items` with spaces only between two of the others: none first (after the fixed ones), last, or next to another.
  /// The layout keeps its own so; a bar trims what it draws so too, after hiding the buttons whose rule hides them now.
  public static func spacedOut(_ items: [Item]) -> [Item] {
    var out: [Item] = []
    for item in items {
      if item.isSpace, out.last.map({ $0.isSpace || isFixed($0) }) ?? true { continue }
      out.append(item)
    }
    while out.last?.isSpace == true { out.removeLast() }
    return out
  }

  /// A place's buttons as drawn when only `keep` of them fit: the first `keep` (less a space that would end them) and
  /// the rest for its "…" list (spaces left out). A space folds with its neighbors.
  public static func fold(_ items: [Item], keep: Int) -> (shown: [Item], folded: [Item]) {
    var keep = min(max(keep, 0), items.count)
    while keep > 0, items[keep - 1].isSpace { keep -= 1 }
    return (Array(items.prefix(keep)), items.dropFirst(keep).filter { !$0.isSpace })
  }

  // MARK: Storage (preferences, live sync, tweaks)

  /// `{"topBar": [token], "titleBar": [token], "sidebar": [token], "removed": [name], "icons": [line]}`: a built-in's
  /// name, `command:<id>`, `space`, or a newer build's; an icon as `<command id> <kind>:<value>` (`CommandIcon.token`),
  /// sorted, only when there are some; and a newer build's lists, as they were. A build before icons keeps `icons` as a
  /// newer build's list and sends it back as it came. The sidebar's bottom row, the row above the pages and the page row
  /// (`pageRow`) only when they aren't Dew's own (read back, a missing one is), so a layout from before them goes back up
  /// exactly as it came.
  public var storage: [String: [String]] {
    var own = ["topBar": topBar.map(\.token), "titleBar": titleBar.map(\.token), "sidebar": sidebar.map(\.token), "removed": removed]
    if sidebarBottom != Self.standardRow(.sidebarBottom) { own["sidebarBottom"] = sidebarBottom.map(\.token) }
    if sidebarActions != Self.standardRow(.sidebarActions) { own["sidebarActions"] = sidebarActions.map(\.token) }
    if pageRow != Self.standardRow(.pageRow) { own["pageRow"] = pageRow.map(\.token) }
    let lines = (icons.map { Self.iconLine($0.key, $0.value) } + otherIconLines).sorted()
    if !lines.isEmpty { own["icons"] = lines }
    return otherLists.merging(own) { _, own in own }
  }

  /// A place's buttons as Dew has them, before anything is hidden.
  private static func standardRow(_ place: Place) -> [Item] { standard.items(place) }

  private static let storageKeys: Set<String> = ["topBar", "titleBar", "sidebar", "sidebarBottom", "sidebarActions", "pageRow", "removed",
                                                 "icons"]

  /// A stored layout; nil (none stored, or not one) is the default buttons. One stored before the sidebar's row was a
  /// place has its built-ins in their default order. The retired tokens (`retiredTokens`) go, wherever they are.
  public init?(storage: [String: Any]?) {
    guard let storage, let top = storage["topBar"] as? [String], let title = storage["titleBar"] as? [String] else { return nil }
    func list(_ key: String) -> [String] { storage[key] as? [String] ?? [] }
    func renamed(_ tokens: [String]) -> [String] { tokens.map { Self.renamedToken($0) } }
    func items(_ tokens: [String]) -> [Item] { renamed(tokens).filter { !Self.retiredTokens.contains($0) }.map(Item.init(token:)) }
    // A hidden External links didn't hide the recent workspace: it comes back.
    let removed = renamed((storage["removed"] as? [String] ?? []).filter { $0 != "externalLinks" })
    self.init(topBar: items(top), titleBar: items(title), sidebar: items(list("sidebar")), sidebarBottom: items(list("sidebarBottom")),
              sidebarActions: items(list("sidebarActions")), pageRow: items(list("pageRow")), removed: removed)
    for (key, value) in storage where !Self.storageKeys.contains(key) {
      if let list = value as? [String] { otherLists[key] = list }
    }
    // Each icon as `<command id> <token>`; a line with no id is kept as it came. Not checked: a symbol this Mac doesn't
    // have, or a kind it doesn't know, is kept and draws Dew's icon (`CommandIcons.spec`).
    for line in storage["icons"] as? [String] ?? [] {
      guard let space = line.firstIndex(of: " "), space != line.startIndex else { otherIconLines.append(line); continue }
      let id = CommandID(String(line[..<space])), token = String(line[line.index(after: space)...])
      if icons[id] == nil { icons[id] = CommandIcon(token: token) } else { otherIconLines.append(line) }
    }
    // A built-in a newer build keeps in a list of its own stays there (not also back in its default place).
    if !otherLists.isEmpty { normalize() }
  }
}

/// When the window is too narrow for every button (the folded ones listed in a menu): the title shrinks
/// first, to `titleMinimum`; then
/// the title bar's buttons fold into a "…" at its end, the last-placed first, then the top bar's. Back and forward, reload
/// (shown on hover, taking the title's room then) and the buttons that only show when they apply never fold. Decided as
/// the bar is laid out (`TopBarRowLayout`, `ViewThatFits`), never from a width kept in state.
public enum ButtonFit {
  /// The page title's least width before buttons fold: its icon and about ten characters.
  public static let titleMinimum: CGFloat = 110
  /// The workspace's name before the title, when the sidebar floats: its icon and the slash (its name shrinks first).
  public static let breadcrumbMinimum: CGFloat = 40
}

/// A right sidebar hidden in split screen puts its buttons at the end of the side card's row, after the right-hand ones
/// and before its toggle, where the side page's title may have little room left. The two groups fold as one row into
/// one "…", at its end. A local page's project button in the side page's pill goes first: to its icon,
/// then into the "…"; then the person's own buttons and the built-ins moved there (the last-placed first), then the side
/// page's button, then focus mode, then Ask Dew. The toggle never folds. Decided from what fits, as
/// the row is laid out: the fewest folded that leave the side page's pill what it needs (its own parts and its title's
/// words, at most `titleWords`, never less than its least room); if none does, all of them. A wider row never folds
/// more, so the folded buttons don't change back and forth as the width moves.
public enum SidebarRowFold {
  /// The most the title asks for: about eleven characters at the bar's 13 pt medium ("Morning - W…" is 87 pt,
  /// "Morning…" 62). A shorter title asks for its own width ("Home": 36).
  public static let titleWords: CGFloat = 80

  /// What the title's words need: its own width, at most `titleWords`.
  public static func need(titleWidth: CGFloat) -> CGFloat { min(max(0, titleWidth), titleWords) }

  /// The order the row's buttons fold in (`sections` in bar order: the right-hand buttons', then the sidebar's row's):
  /// the person's own, the spaces' neighbors and the built-ins moved there first, the last-placed first; then the side
  /// page's button, focus mode and Ask Dew. The toggle isn't in it (nor in the sections).
  public static func foldOrder(_ sections: [[ButtonLayout.Item]]) -> [ButtonLayout.Item] {
    let items = sections.joined().filter { item in
      switch item {
      case .builtIn(.sidebarToggle), .space, .unknown: return false
      default: return true
      }
    }
    func rank(_ item: ButtonLayout.Item) -> Int {
      switch item {
      case .builtIn(.splitScreen): return 1
      case .builtIn(.focusMode): return 2
      case .builtIn(.dewAgent): return 3
      default: return 0
      }
    }
    return items.enumerated().sorted { a, b in
      let ra = rank(a.element), rb = rank(b.element)
      return ra != rb ? ra < rb : a.offset > b.offset
    }.map(\.element)
  }

  /// `sections` with the first `count` of `foldOrder(sections)` folded: each section's buttons that show (spaced out:
  /// a space goes with a neighbor) and what the one "…" lists, in bar order.
  public static func split(_ sections: [[ButtonLayout.Item]], folding count: Int)
    -> (shown: [[ButtonLayout.Item]], folded: [ButtonLayout.Item]) {
    let gone = Set(foldOrder(sections).prefix(max(0, count)))
    let shown = sections.map { ButtonLayout.spacedOut($0.filter { !gone.contains($0) }) }
    return (shown, sections.joined().filter { gone.contains($0) })
  }

  /// The row's width with each count folded, from none to all (`folded`'s `widths`): `measure` gets each section's buttons
  /// that show and whether the "…" does.
  public static func widths(_ sections: [[ButtonLayout.Item]],
                            measure: (_ shown: [[ButtonLayout.Item]], _ overflow: Bool) -> CGFloat) -> [CGFloat] {
    (0...foldOrder(sections).count).map { count in
      let split = split(sections, folding: count)
      return measure(split.shown, !split.folded.isEmpty)
    }
  }

  /// The steps with a project button first (`ProjectFold`): the row whole with the project's whole width (`project.whole`),
  /// then its icon's, then the project in the "…" (`rowWithOverflow`: the row whole and its "…"), then `rowWidths` from
  /// one button folded on. Without a project, `rowWidths` as they are.
  /// `dewAgentWords`: how much wider Ask Dew's key is with its words than with its glyph (it says its name in the
  /// sidebar's row where there's room): one more step before all of them, everything out and its words, then its glyph
  /// (`rowWidths` are with its glyph).
  public static func steps(rowWidths: [CGFloat], rowWithOverflow: CGFloat, project: (whole: CGFloat, icon: CGFloat)?,
                           dewAgentWords: CGFloat? = nil) -> [CGFloat] {
    guard let whole = rowWidths.first else { return rowWidths }
    var steps = rowWidths
    if let project { steps = [whole + project.whole, whole + project.icon, rowWithOverflow] + rowWidths.dropFirst() }
    if let dewAgentWords, dewAgentWords > 0, let first = steps.first { steps.insert(first + dewAgentWords, at: 0) }
    return steps
  }

  /// `split` with Ask Dew's words first when they're a step (`dewAgentWords`), then the project's two steps (`steps`):
  /// how the project button shows, whether Ask Dew's key shows its glyph, and the buttons that show and fold.
  public static func split(_ sections: [[ButtonLayout.Item]], folding count: Int, project: Bool, dewAgentWords: Bool = false)
    -> (shown: [[ButtonLayout.Item]], folded: [ButtonLayout.Item], project: ProjectFold?, compactDewAgent: Bool) {
    let compact = !dewAgentWords || count > 0
    let count = dewAgentWords ? max(0, count - 1) : count
    guard project else {
      let split = split(sections, folding: count)
      return (split.shown, split.folded, nil, compact)
    }
    let fold: ProjectFold = count <= 0 ? .whole : count == 1 ? .icon : .folded
    let split = split(sections, folding: max(0, count - 2))
    return (split.shown, split.folded, fold, compact)
  }

  /// How many fold: the fewest whose row (`widths[k]`: the buttons' width with the first k folded and the "…", k from 0
  /// to all of them) leaves the pill `need` of its `room` (the room it has with no buttons at all); else all of them, unless
  /// folding them all frees nothing (one button: its "…" is as wide), then none.
  public static func folded(room: CGFloat, need: CGFloat, widths: [CGFloat]) -> Int {
    guard let whole = widths.first, let least = widths.last else { return 0 }
    for (k, width) in widths.enumerated() where room - width >= need { return k }
    return least < whole ? widths.count - 1 : 0
  }

  /// What the pill needs: its own `parts` and its title's words (`need`), never less than its least room (`reserve`).
  public static func pillNeed(parts: CGFloat, titleNeed: CGFloat, reserve: CGFloat) -> CGFloat {
    max(reserve, parts + titleNeed)
  }

  /// Whether the title's width can change how many fold at this room: only when its words' least (none) and most
  /// (`titleWords`) give different answers (so a page's title is read, and measured, only then).
  public static func dependsOnTitle(room: CGFloat, parts: CGFloat, reserve: CGFloat, widths: [CGFloat]) -> Bool {
    folded(room: room, need: pillNeed(parts: parts, titleNeed: 0, reserve: reserve), widths: widths)
      != folded(room: room, need: pillNeed(parts: parts, titleNeed: titleWords, reserve: reserve), widths: widths)
  }
}

/// How a local page's project button shows in a title pill short of room, the title keeping its least: whole (its
/// mark, project and branch),
/// its mark alone, or in the "…".
public enum ProjectFold: Int, Comparable, Sendable {
  case whole, icon, folded

  public static func < (a: ProjectFold, b: ProjectFold) -> Bool { a.rawValue < b.rawValue }

  /// A title pill's ways to show, the most first, for a pill that folds its own buttons (`variants` of them, the most
  /// shown first): with a project button, it goes to its icon, then into the "…", before any of the others fold.
  public static func pillSteps(variants: Int, project: Bool) -> [(variant: Int, project: ProjectFold?)] {
    let rest = (0..<max(1, variants)).map { (variant: $0, project: project ? ProjectFold.folded : nil) }
    return project ? [(0, .whole), (0, .icon)] + rest : rest
  }
}
