import AppKit
import DewCore

/// "Your buttons" (`ButtonLayout`): what a place's buttons show now and what they do. A built-in in its own place is
/// drawn by the view made for it there (the top bar's `TopBarRightButtons.home`, the title pill's own), so it never
/// drifts from what the bar always did; anywhere else, and from a "…" list, it runs its command (`BuiltIn.command`).
@MainActor
enum BarButtons {
  static func panelSymbol(_ open: Bool) -> String { open ? "panel.side.open" : "panel.side.closed" }

  static func sidebarSymbol(_ app: AppState) -> String {
    let side = app.layout.sidebarPlacement
    guard !side.isHorizontal else { return side.toggleSymbol }
    let collapsing = app.layout.showLeftPanel && (!app.layout.leftPanelFloatingEnabled || (app.focus.focusMode && !app.sidebarAddressSelected))
    let edge = side == .right ? "right" : "left"
    return "panel.\(edge)." + (collapsing ? "open" : "closed")
  }

  static func sidePageOpen(_ app: AppState) -> Bool {
    app.rightPanel.isShowingOrOpening && (app.rightPanel.sideViewType == .sideWebView || app.rightPanel.sideViewType == .home)
  }

  static func panelTitle(_ app: AppState) -> String {
    sidePageOpen(app) ? "Close side page" : "Open side page"
  }

  /// Whether a built-in's rule lets it show now, in either bar: downloads while there are some. Agents already has its
  /// chat in the center. Elsewhere Ask Dew also shows with AI off, to open Settings › AI.
  static func applies(_ b: ButtonLayout.BuiltIn, app: AppState) -> Bool {
    switch b {
    // In a narrow window the sidebar floats and its toggle cannot leave Focus.
    case .focusMode: return !app.sidebarAddressSelected || app.layout.isSmallWindow
    case .downloads: return app.downloads.hasDownloads
    case .dewAgent: return app.currentWorkspace?.isAgents != true
    // The sidebar's bottom row is there with the workspace row; Dew's own workspaces while they are.
    // The recent workspace's too, disabled while there's none to go back to.
    case .allWorkspaces, .create, .recentWorkspace: return app.workspaceRow.isOn
    case .junkDrawer, .agentHub:
      return app.workspaceRow.isOn && WorkspaceRowSlots.special(app).contains { $0.specialRank == b.specialRank }
    // As the broom shows (`WorkspaceActions`).
    case .tidy: return AppExtras.sidebar?.tidyIsOn(app: app) == true
    default: return true
    }
  }

  /// Whether a command runs here now (the command bar offers its row): one of the person's own that's off, for another
  /// workspace, or an AI one with Ask Dew off doesn't. A hidden one doesn't count toward `ButtonLayout.maxOwnButtons`.
  static func runs(_ id: CommandID, app: AppState) -> Bool { app.commandSystem?.env.row(id) != nil }

  /// A command's glyph as a button: its row's, but New page's magnifier (its command-bar row's) would read as a second
  /// Lazy Search on a bar, so it's a plus there.
  /// The person's own icon for the command (`CommandRow.iconChosen`) stays as they chose it.
  static func icon(_ id: CommandID, row: CommandRow?) -> IconSpec {
    if id == .newPage, row?.iconChosen != true { return .symbol("plus") }
    return row?.icon ?? .symbol("command")
  }

  /// A built-in's own button with the person's icon for its command (`CommandIcons`), and the glyphs it replaces.
  static func chosen(_ b: ButtonLayout.BuiltIn, app: AppState) -> ChosenGlyph {
    ChosenGlyph(icon: b == .backForward ? nil : app.preferences.buttonLayout.icons[b.command], rest: b.restSymbols)
  }

  /// A glyph in the sidebar's bottom row or the row above the pages, whose own are outlines (the "+", the broom): Dew's
  /// filled symbol as its outline when there is one (design rule I4: one style in a row). An icon the person chose
  /// stays as they chose it (a chosen `lock.fill` stays filled).
  static func rowGlyph(_ item: ButtonLayout.Item, app: AppState) -> IconSpec {
    switch item {
    case .builtIn(let b):
      let icon = liveIcon(b, app: app)
      if let chosen = app.preferences.buttonLayout.icons[b.command], CommandIcons.spec(chosen) == icon { return icon }
      return outline(icon)
    case .command(let id):
      let row = app.commandSystem?.env.row(id)
      let icon = icon(id, row: row)
      return row?.iconChosen == true ? icon : outline(icon)
    case .space, .unknown:
      return .symbol("command")
    }
  }

  /// Dew's filled symbol's outline, when there is one (`rowGlyph`; never an icon the person chose).
  private static func outline(_ icon: IconSpec) -> IconSpec {
    guard case .symbol(let name) = icon, name.hasSuffix(".fill") else { return icon }
    let base = String(name.dropLast(5))
    return NSImage(systemSymbolName: base, accessibilityDescription: nil) == nil ? icon : .symbol(base)
  }

  /// The layout's `Counting`, as the editor checks a place's room.
  static func counting(_ app: AppState) -> ButtonLayout.Counting { { runs($0, app: app) } }

  /// Which commands a page row takes (`PageCommands`), the person's own looked up in the library.
  static func actsOnPage(_ app: AppState) -> ButtonLayout.ActsOnPage { { [weak app] in PageCommands.acts($0, library: app?.library) } }

  /// A place's buttons that show now (by their rule), spaces only between two of them. Back and forward and reload are
  /// the title pill's to place (`TitlePill`); they're left out here.
  static func shown(_ place: ButtonLayout.Place, app: AppState) -> [ButtonLayout.Item] {
    ButtonLayout.spacedOut(app.preferences.buttonLayout.items(place).filter { item in
      switch item {
      case .builtIn(.backForward), .builtIn(.reload): return place != .titleBar && item == .builtIn(.reload)
      // Drawn by the sidebar's row itself, first (`TopBarLeftSegment`).
      case .builtIn(.sidebarToggle): return false
      case .builtIn(let b): return applies(b, app: app)
      case .command(let id): return runs(id, app: app)
      case .space: return true
      case .unknown: return false
      }
    })
  }

  /// Runs a button away from its own place, or from a "…" list: its command, as the command bar runs it.
  static func run(_ item: ButtonLayout.Item, app: AppState) {
    if item == .builtIn(.splitScreen) { app.toggleSidePage(); return }
    guard let command = item.command else { return }
    app.commandSystem?.env.run(command)
  }

  /// A button's name in lists, tooltips and VoiceOver: a built-in's, a command's row's, or, for one of the person's own
  /// that can't run here, its name in the library (never its id).
  static func title(_ item: ButtonLayout.Item, app: AppState) -> String {
    describe(item, env: app.commandSystem?.env, library: app.library).title
  }

  /// The glyph a built-in shows away from its own place, as it is now: focus mode's target while on, reload's stop while
  /// loading, the full-color mark while chat is open.
  static func liveIcon(_ b: ButtonLayout.BuiltIn, app: AppState) -> IconSpec {
    let icon = ownLiveIcon(b, app: app)
    // The person's icon (`ChosenGlyph`): drawn as the person's own commands' are here.
    if case .symbol(let name) = icon, let chosen = chosen(b, app: app).spec(for: name) { return chosen }
    // A custom asset (Ask Dew's) by its name: its chosen icon whether lit or not.
    if case .custom(let name) = icon, let chosen = chosen(b, app: app).spec(for: name) { return chosen }
    return icon
  }

  private static func ownLiveIcon(_ b: ButtonLayout.BuiltIn, app: AppState) -> IconSpec {
    switch b {
    case .focusMode: return .symbol(app.focus.focusMode ? "target" : "circle.circle")
    case .splitScreen: return .symbol(panelSymbol(sidePageOpen(app)))
    case .dewAgent:
      let open = app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant
      return .symbol(open ? DewAgentButton.closeSymbol : DewAgentButton.askSymbol)
    case .reload: return .symbol((app.mainPaneTab ?? app.focusedTab)?.liveState.displaysLoading == true ? "xmark" : "arrow.clockwise")
    default: return b.icon
    }
  }

  /// Side Page uses the split icon in every placement (2026-12-07).
  static let sidePageSymbol = "rectangle.split.2x1"

  /// A built-in's tooltip away from its own place, as its own says it.
  static func toolTip(_ b: ButtonLayout.BuiltIn, app: AppState) -> DewToolTip {
    switch b {
    case .focusMode:
      return DewToolTip("\(app.focus.focusMode ? "Leave" : "Enter") focus mode",
                        shortcut: app.focus.focusMode ? app.keycaps(Shortcut(.escape, .command)) : app.keycaps(.focusMode))
    case .splitScreen:
      // The panel shortcut can close or restore chat. Advertise it only when it targets a side page.
      let page = sidePageOpen(app) || (!app.rightPanel.isShowingOrOpening && app.currentWorkspace?.secondaryTab != nil)
      return DewToolTip(panelTitle(app), shortcut: page ? app.keycaps(.toggleRightPanel) : [])
    case .downloads:
      let showing = app.rightPanel.showing && app.rightPanel.sideViewType == .downloadManager
      return DewToolTip(showing ? "Hide downloads" : "Show downloads")
    case .dewAgent:
      if app.rightPanel.isShowingOrOpening && app.rightPanel.sideViewType == .assistant { return DewToolTip("Close Chat") }
      return DewToolTip("Ask Dew", shortcut: app.keycaps(.toggleAssistant))
    case .reload:
      let loading = (app.mainPaneTab ?? app.focusedTab)?.liveState.displaysLoading == true
      return DewToolTip(loading ? "Stop loading" : "Reload page", shortcut: app.keycaps(.reloadPage))
    default: return DewToolTip(b.title, shortcut: app.keycaps(b.command))
    }
  }

  /// Each top bar button is its own evenly spaced slot (2026-12-07).
  static func groups(_ items: [ButtonLayout.Item]) -> [[ButtonLayout.Item]] {
    items.map { [$0] }
  }
}

/// The variants a place may be drawn as, most buttons first (the place shows the first that fits: `TopBarRightButtons`
/// and the title pill pick it from their room, the sidebar's row by `ViewThatFits`): its first `keep` buttons and, when
/// some folded, a "…" listing the rest. The last keeps none.
struct ButtonFold: Identifiable {
  let shown: [ButtonLayout.Item]
  let folded: [ButtonLayout.Item]
  /// Ask Dew shows its glyph on its key, not its words (`dewAgentWords` variants: the sidebar's row too narrow for them).
  var compactDewAgent = false
  /// How many folded: the variant with none folded is the same view whatever comes or goes (a download starting, a
  /// button added), so the place's buttons aren't torn down and rebuilt, and they glide (keyed by how many showed, a
  /// download starting would rebuild the whole cluster).
  var id: Int { folded.count * 2 + (compactDewAgent ? 1 : 0) }

  /// The most buttons first. `dewAgentWords` (the sidebar's row, where Ask Dew says its name): each fold with Ask Dew
  /// shown comes with its words, then with its glyph, before one more button folds (a `TopBar.wholeRowWidth` sidebar keeps Ask Dew
  /// and Lazy Search whole).
  static func variants(_ items: [ButtonLayout.Item], dewAgentWords: Bool = false) -> [ButtonFold] {
    var out: [ButtonFold] = []
    var seen = Set<Int>()
    for keep in stride(from: items.count, through: 0, by: -1) {
      let (shown, folded) = ButtonLayout.fold(items, keep: keep)
      // A space folding with its neighbor gives the same variant twice.
      guard seen.insert(folded.count).inserted else { continue }
      out.append(ButtonFold(shown: shown, folded: folded))
      if dewAgentWords, shown.contains(.builtIn(.dewAgent)) { out.append(ButtonFold(shown: shown, folded: folded, compactDewAgent: true)) }
    }
    return out
  }
}

// MARK: - The "…" lists' rows (`ButtonOverflowList`)

extension BarButtons {
  /// The clicked list is the key window: the command runs in the window it came from (its modals show only in the
  /// active window), so that one is key again first. Only when the list's own popover is key (not another Dew window).
  static func giveKeyBack(_ app: AppState) {
    guard let window = app.window, let key = NSApp.keyWindow, key.parent === window else { return }
    window.makeKey()
  }

  /// A button's name, glyph and shortcut. One of the person's own whose command can't run here is named from the library
  /// (`UserCommands.name`), never shown as its id. (A newer build's token has no button: it isn't drawn.)
  static func describe(_ item: ButtonLayout.Item, env: CommandEnvironment?,
                       library: BrowserLibrary? = nil) -> (title: String, icon: IconSpec, shortcut: [String]) {
    if case .builtIn(let b) = item {
      // The person's icon for its command (`CommandIcons`); back and forward keep their arrows.
      let chosen = b == .backForward ? nil : env?.chosenIcon?(b.command)
      return (b.title, chosen ?? b.icon, env?.shortcuts.keycaps(for: b.command) ?? [])
    }
    if item.isSpace { return ("Space", .symbol("square.dashed"), []) }
    if case .command(let id) = item, let env, let row = env.row(id) {
      return (row.title, BarButtons.icon(id, row: row), env.rowShortcutStrings(id, row: row))
    }
    if case .command(let id) = item, let named = UserCommands.name(of: id, in: library) {
      return (named.title, .symbol(named.emoji), [])
    }
    if case .command = item { return ("A command", .symbol("command"), []) }
    return (item.token, .symbol("command"), [])
  }

  static func isDisabled(_ item: ButtonLayout.Item, env: CommandEnvironment?) -> Bool {
    guard case .command(let id) = item else { return false }
    return env?.row(id)?.disabled ?? true
  }

  /// A command run on the side page (its pill's buttons, its "…"'s rows): read from its side twin's row
  /// (`PageCommands.sideTwins`: Pin page reads as Pin side page, on or off by the side page, with its keys); with no
  /// twin it acts on whatever page it's given, so it's on while it can run here, with its own keys. `runs` false: its
  /// button doesn't show (no row, as `runs`; or nothing to do there, `PageCommands.mainOnly`).
  static func onSidePage(_ id: CommandID, env: CommandEnvironment?) -> (runs: Bool, disabled: Bool, shortcut: [String]) {
    guard let env, !PageCommands.mainOnly.contains(id) else { return (false, true, []) }
    let read = PageCommands.sideTwins[id] ?? id
    guard let row = env.row(read) else { return (false, true, []) }
    return (true, read != id && row.disabled, env.rowShortcutStrings(read, row: row))
  }
}

/// The person's icon for a built-in's command on that built-in's own button (`TopBarButton`, `PillIconButton`): drawn
/// instead of the button's glyph while the glyph is one of `rest`, its glyph at rest (none: any). The glyphs that say a
/// state stay as Dew draws them: reload's Stop while loading, focus mode's target while on.
struct ChosenGlyph: Equatable {
  var icon: CommandIcon?
  var rest: Set<String> = []

  /// What the button draws for `symbol` (nil: a glyph with no symbol name, an asset): the chosen icon's `IconSpec`
  /// (`CommandIcons.spec`) at rest, nil to draw its own.
  func spec(for symbol: String?) -> IconSpec? {
    guard let icon, rest.isEmpty || symbol.map(rest.contains) == true else { return nil }
    return CommandIcons.spec(icon)
  }

  /// A chosen SF Symbol at rest, drawn as the button's own symbol (its ink, tint and hover); nil otherwise.
  func symbolName(for symbol: String) -> String? {
    guard case .symbol(let name)? = icon, rest.isEmpty || rest.contains(symbol), CommandIcons.symbolExists(name) else { return nil }
    return name
  }
}

extension ButtonLayout.BuiltIn {
  /// Its button's glyphs at rest, the ones the person's icon replaces (`ChosenGlyph`); empty: every glyph it shows.
  var restSymbols: Set<String> {
    switch self {
    case .focusMode: return ["circle.circle"]
    case .reload: return ["arrow.clockwise"]
    case .downloads: return ["arrow.down.circle"]
    case .copyLink: return ["link"]
    // A custom Ask icon must still give way to Close Chat.
    case .dewAgent: return [DewMark.monochrome]
    default: return []
    }
  }
}

/// Calls `redraw` when the person's icons may draw differently (`CommandIcons.changed`), for a surface whose own
/// observation wouldn't see it: a drawn symbol arriving after the icon that names it. Stops when it goes.
@MainActor
final class CommandIconsWatch {
  // Only read again in deinit, to remove it.
  nonisolated(unsafe) private let token: NSObjectProtocol

  init(_ redraw: @escaping @MainActor () -> Void) {
    token = NotificationCenter.default.addObserver(forName: CommandIcons.changed, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { redraw() }
    }
  }

  deinit { NotificationCenter.default.removeObserver(token) }
}
