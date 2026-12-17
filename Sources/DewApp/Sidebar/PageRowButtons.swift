import AppKit
import DewCore

/// A page row's buttons as the person set them (`ButtonLayout.Place.pageRow`): Dew's ⋯, pin and ✓ that show, and the
/// person's own commands, in their order, read from the preferences once per window for all its rows
/// (`RowInputs.Common.pageRow`). Spaces and a newer build's tokens aren't drawn here.
///
/// The person's own show on hover with ⋯, each a `TabActionButton` with its command's icon (an outline where Dew's is a
/// filled symbol, as the sidebar's rows draw them: one style in a row), and run on the row's page
/// (`CommandEnvironment.run(_:target:)`), as the page's menu acts on it. Only commands that act on one page
/// (`PageCommands`) and can run here (their command-bar row is offered now) are drawn; checked as the row shows them,
/// on hover, not while every row reads what it shows. A narrow row, and a pair's row, lists them at the top of the page's
/// menu instead (`menuItems`).
struct PageRowLayout: Equatable {
  /// The row's buttons in order: Dew's three that show, and the person's commands.
  var items: [ButtonLayout.Item] = PageRowLayout.standardItems
  /// "double-click to rename" is hidden (`ButtonLayout.Part.renameHint`).
  var hidesRenameHint = false

  static let standardItems = ButtonLayout.standard.items(.pageRow)

  init() {}

  init(_ layout: ButtonLayout) {
    items = layout.items(.pageRow).filter { item in
      switch item {
      case .builtIn(let b): return b.defaultPlace == .pageRow
      case .command: return true
      case .space, .unknown: return false
      }
    }
    hidesRenameHint = layout.hides(.renameHint)
  }

  func shows(_ b: ButtonLayout.BuiltIn) -> Bool { items.contains(.builtIn(b)) }

  /// `items` as a page's row draws them: on a pinned page's, the pin goes just after ✓ (⋯, ✓, pin by default), so the
  /// pin keeps its place at the end as ⋯ and ✓ show on hover, and the two are told apart, one to mark it done, one to
  /// unpin it. The row keeps the order it had while the pointer is on it (`TabRow.orderPinned`).
  func items(pinned: Bool) -> [ButtonLayout.Item] {
    guard pinned, let pin = items.firstIndex(of: .builtIn(.pagePin)), let done = items.firstIndex(of: .builtIn(.pageDone)),
          pin < done else { return items }
    var ordered = items
    ordered.insert(.builtIn(.pagePin), at: done + 1)
    ordered.remove(at: pin)
    return ordered
  }

  /// The person's commands, in order, at most `maxOwnPageRowButtons` (a layout another build or a tweak wrote may have
  /// more: kept, not drawn), not yet checked for whether they can run here.
  var commands: [CommandID] {
    Array(items.compactMap { if case .command(let id) = $0 { id } else { nil } }.prefix(ButtonLayout.maxOwnPageRowButtons))
  }
}

@MainActor
enum PageRowButtons {
  /// The narrowest the title gets before the person's own buttons fold into ⋯'s menu, the last-placed first: its icon's
  /// room and about ten characters.
  static let titleRoom: CGFloat = 80

  /// Of `commands`, those a page row draws now: each acts on one page and can run here.
  static func runnable(_ commands: [CommandID], app: AppState) -> [CommandID] {
    commands.filter { PageCommands.acts($0, library: app.library) && BarButtons.runs($0, app: app) }
  }

  /// The person's own on page rows that a page's menu lists first (a pair's row has no room for them): those that can
  /// run now (`runnable`), from the window's preferences, but not one the menu lists already (`notListed`).
  static func menuOwn(app: AppState) -> [CommandID] { notListed(runnable(PageRowLayout(app.preferences.buttonLayout).commands, app: app)) }

  /// Of `ids`, those the page's menu doesn't list already (`listedInMenu`): the person's own it lists first.
  static func notListed(_ ids: [CommandID]) -> [CommandID] { ids.filter { !listedInMenu.contains($0) } }

  /// A command's glyph on the row (`BarButtons.rowGlyph`).
  static func glyph(_ id: CommandID, app: AppState) -> IconSpec { BarButtons.rowGlyph(.command(id), app: app) }

  static func title(_ id: CommandID, app: AppState) -> String { BarButtons.title(.command(id), app: app) }

  /// Its tooltip: its name and its keys.
  static func toolTip(_ id: CommandID, app: AppState) -> DewToolTip {
    let env = app.commandSystem?.env
    let shortcut = env?.row(id).flatMap { env?.rowShortcutStrings(id, row: $0) } ?? []
    return DewToolTip(title(id, app: app), shortcut: shortcut)
  }

  /// Runs `id` on `page`, whatever page is in front, as the command bar runs it on a named page.
  static func run(_ id: CommandID, on page: BrowserTab, app: AppState) {
    guard app.tab(page.id) != nil else { return }
    app.commandSystem?.env.run(id, target: .page(page.id), source: .button)
  }

  /// The page commands whose job the page's menu already lists in its own list (Mark as done, Pin, Rename, Indent,
  /// Duplicate, Shift to Side page, Open in mini-window): folded there, they'd be that item twice. A submenu's (Share's
  /// Copy link, Pinned URL's) aren't: as a button folded to the top, they're one step nearer.
  static let listedInMenu: Set<CommandID> = [
    .doneMainPage, .doneSidePage, .pinMainPage, .unpinMainPage, .pinSidePage, .unpinSidePage,
    .renameMainPage, .renameSidePage, .makeSubpage, .removeSubpage, .makeSideSubpage, .removeSideSubpage,
    .duplicateMainPage, .duplicateSidePage, .sendToSideView, .sendToMainView,
    .toggleMainPagePopOut, .toggleSidePagePopOut,
  ]

  /// The person's own for `page`, at the top of its menu (with a divider after them): a narrow row's that folded, or a
  /// pair's row's (none: nothing), as `menuOwn` and `TabRow`'s pick them (`notListed`).
  static func menuItems(_ ids: [CommandID], page: BrowserTab, app: AppState) -> [DewMenuItem] {
    guard !ids.isEmpty else { return [] }
    let items: [DewMenuItem] = ids.map { id in
      let icon = glyph(id, app: app)
      var symbol: String?
      if case .symbol(let name) = icon, NSImage.symbol(named: name) != nil { symbol = name }
      return .button(title(id, app: app), systemImage: symbol) { [weak app] in
        guard let app else { return }
        run(id, on: page, app: app)
      }
    }
    return items + [.divider]
  }
}
