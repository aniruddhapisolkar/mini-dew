import AppKit
import DewCore

/// `dew buttons`: lists the buttons in the top bar, the title pill, the sidebar's top row, its bottom row, the row above
/// the pages and every page's row, and the sidebar's parts that hide (the favorites' Add box, the New Page row, a page
/// row's rename hint), and adds, hides, shows,
/// moves or resets them as Customize Buttons does, or sets a command's icon
/// (`CommandIcons`: every button and row for it follows) or puts Dew's back: the same synced layout
/// (`Preferences.buttonLayout`), held to its rules (`ButtonLayout.applying`), each change with a toast and its Undo (⌘Z).
/// Dew Agent's change, after its card (`buttonsAllowedOnCard`), has its Undo in the chat.
extension DewCommands {
  /// Set while Dew Agent makes the change the person allowed on its card: the chat's step carries its Undo.
  @TaskLocal static var buttonsAllowedOnCard = false

  func buttons(_ args: DewArguments) throws -> Output {
    let app = try app
    let verb = args.positionals.first?.lowercased() ?? "list"
    let rest = Array(args.positionals.dropFirst())
    let layout = app.preferences.buttonLayout
    func name(_ item: ButtonLayout.Item) -> String { BarButtons.title(item, app: app) }

    if verb == "list" || verb == "ls" {
      let entries = layout.entries(title: name, showsNow: { Self.showsNow($0, app: app) })
      var lines: [String] = []
      // "Downloads (icon: arrow.down.to.line)": the person's icon for its command, when there's one.
      func shown(_ e: ButtonLayout.Entry, _ words: String) -> String {
        e.icon.map { "\(words) (icon: \(CommandIcons.describe($0)))" } ?? words
      }
      for place in ButtonLayout.Place.allCases {
        let here = entries.filter { $0.place == place }.map { shown($0, $0.state == .whenNeeded ? "\($0.title) (when needed)" : $0.title) }
        lines.append("\(place.title) (\(place.argument)): \(here.isEmpty ? "none" : here.joined(separator: ", "))")
      }
      let hidden = entries.filter { $0.state == .hidden }.map { shown($0, $0.title) }
      lines.append("Hidden: \(hidden.isEmpty ? "none" : hidden.joined(separator: ", "))")
      // Icons for commands with no button: their rows show them.
      let onBars = Set(entries.compactMap(\.item.command))
      let others = layout.icons.filter { !onBars.contains($0.key) }.map { id, icon in
        "\(name(.command(id))) (\(CommandIcons.describe(icon)))"
      }.sorted()
      if !others.isEmpty { lines.append("Other icons: \(others.joined(separator: ", "))") }
      let parts = ButtonLayout.Part.allCases.map { "\($0.title) (\(layout.hides($0) ? "hidden" : "shown"))" }
      lines.append("Sidebar parts: \(parts.joined(separator: ", "))")
      var data: [[String: Any]] = entries.map { e in
        var row: [String: Any] = ["button": e.title, "id": e.item.isSpace ? "space" : e.item.token,
                                  "place": e.place.map { $0.argument as Any } ?? NSNull(), "state": e.state == .whenNeeded ? "when-needed" : e.state.rawValue]
        if let icon = e.icon { row["icon"] = icon.token }
        return row
      }
      for (id, icon) in layout.icons where !onBars.contains(id) {
        data.append(["button": name(.command(id)), "id": ButtonLayout.Item.command(id).token, "place": NSNull(), "state": "no-button", "icon": icon.token])
      }
      for part in ButtonLayout.Part.allCases {
        data.append(["button": part.title, "id": part.rawValue, "place": "sidebar-part", "state": layout.hides(part) ? "hidden" : "shown"])
      }
      return Output(lines.joined(separator: "\n"), data: data)
    }

    func place(_ option: String) throws -> ButtonLayout.Place? {
      guard let text = args[option: option] else { return nil }
      guard let place = ButtonLayout.Place.named(text) else {
        throw Failure("--\(option) takes \(ButtonLayout.Place.arguments)", code: 2)
      }
      return place
    }
    func after() throws -> ButtonLayout.Item? { try args[option: "after"].map { try buttonItem($0, place: try place("in")) } }
    func one(_ usage: String) throws -> String {
      guard !rest.isEmpty else { throw Failure("usage: dew buttons \(usage)", code: 2) }
      return rest.joined(separator: " ")
    }
    let places = ButtonLayout.Place.allCases.map(\.argument).joined(separator: "|")
    let edit: ButtonEdit
    switch verb {
    case "add":
      let into = try place("in")
      let item = try buttonItem(try one("add <command> [--in \(places)] [--after <button>]"), adding: true, place: into)
      edit = .add(item, in: into, after: try after())
    case "hide", "remove":
      let name = try one("hide <button> [--in \(places)]")
      if let part = sidebarPart(name) { edit = .hidePart(part) } else {
        let into = try place("in")
        edit = .hide(ButtonLayout.item(try buttonItem(name, place: into), for: into), in: into)
      }
    case "show":
      let name = try one("show <button> [--in \(places)] [--after <button>]")
      if let part = sidebarPart(name) {
        edit = .showPart(part)
      } else {
        let into = try place("in")
        edit = .show(try buttonItem(name, adding: true, place: into), in: into, after: try after())
      }
    case "move":
      guard let into = try place("in") else { throw Failure("usage: dew buttons move <button> --in \(places) [--after <button>]", code: 2) }
      let item = try buttonItem(try one("move <button> --in \(places) [--after <button>]"), place: into)
      edit = .move(item, in: into, after: try after())
    case "reset":
      edit = .reset
    case "icon":
      // `icon <button> <icon>`, or `icon <button> --icon <icon>`: an SF Symbol's name or one emoji; `default` puts back Dew's.
      let usage = "icon <button> <SF Symbol name, emoji or default>"
      var words = rest
      let typed: String
      if let option = args[option: "icon"] { typed = option } else {
        guard words.count >= 2 else { throw Failure("usage: dew buttons \(usage)", code: 2) }
        typed = words.removeLast()
      }
      guard !words.isEmpty else { throw Failure("usage: dew buttons \(usage)", code: 2) }
      let icon: CommandIcon?
      do { icon = try CommandIcons.check(typed) } catch let problem as CommandIconProblem { throw Failure(problem.message) }
      edit = .icon(try buttonItem(words.joined(separator: " ")), icon)
    case "reset-icons":
      edit = .resetIcons
    default:
      throw Failure("no dew buttons \(verb): list, add, hide, show, move, reset, icon or reset-icons", code: 2)
    }
    let result: ButtonEditResult
    do {
      result = try layout.applying(edit, title: name, counting: BarButtons.counting(app), actsOnPage: BarButtons.actsOnPage(app))
    } catch let problem as ButtonEditProblem {
      if !problem.refused { return Output(problem.message + " Nothing changed.", data: ["changed": false, "message": problem.message]) }
      throw Failure(problem.message)
    }
    Self.applyButtons(result.layout, summary: result.summary, app: app)
    return Output(result.summary, data: ["changed": true, "message": result.summary])
  }

  /// Whether a button on a bar is drawn now: a built-in by its rule (downloads while there are some), a command when it
  /// can run here. Back and forward (once a page has history) and reload (the pointer on the title bar) are the title
  /// pill's own: "when needed", as Customize Buttons lists them.
  static func showsNow(_ item: ButtonLayout.Item, app: AppState) -> Bool {
    switch item {
    case .builtIn(.backForward), .builtIn(.reload): return false
    case .builtIn(let b): return BarButtons.applies(b, app: app)
    case .command(let id): return BarButtons.runs(id, app: app)
    case .space, .unknown: return true
    }
  }

  /// The new layout, as Customize Buttons sets it (synced), with a toast whose Undo (⌘Z too) puts back what was there,
  /// while nothing else changed it since.
  static func applyButtons(_ layout: ButtonLayout, summary: String, app: AppState) {
    let before = app.preferences.buttonLayout
    keepDrawnDrafts(in: layout, app: app)
    app.preferences.buttonLayout = layout
    // Dew Agent's change, after its card: the chat's step carries the Undo, so no second one here.
    guard !buttonsAllowedOnCard else { return }
    // The top bar's buttons only.
    app.effects.registerUndo(title: summary, menuName: "Button Change", stack: false, scope: .none, undo: { [weak app] in
      guard let app, app.preferences.buttonLayout == layout else { return }
      app.preferences.buttonLayout = before
    }, cleanup: nil)
    let toast = toastWords(summary)
    app.effects.present(toast: ActionToast(title: toast.title, subtitle: toast.where, icon: "rectangle.3.group", showsUndo: true))
  }

  /// Settings › General › Look's Reset buttons (`.reset`: every place, the sidebar's rows, page rows and the hidden parts,
  /// the icons kept) and Reset icons (`.resetIcons`: the icons only), as `dew buttons reset` and `reset-icons` apply them:
  /// synced, with a toast whose Undo puts them back. Nothing when there's nothing to put back.
  static func resetButtons(_ edit: ButtonEdit, app: AppState) {
    guard edit == .reset || edit == .resetIcons,
          let result = try? app.preferences.buttonLayout.applying(edit, title: { $0.token }) else { return }
    applyButtons(result.layout, summary: result.summary, app: app)
  }

  /// The toast's words: the summary as its title while it fits the title's one line ("Added Lock page to the top bar");
  /// longer, the place goes under it ("Added Rename page" / "To the row above your pages"), so it's never cut.
  static func toastWords(_ summary: String) -> (title: String, where: String?) {
    let font = DewType.font(13, weight: .medium)
    // The toast's title room: its 350 pt less 18 pt either side, the icon's 30 pt column and its ✕.
    let room = Toasts.width - 36 - 30 - 24
    guard (summary as NSString).size(withAttributes: [.font: font]).width > room,
          let cut = [" to the ", " from the ", " in the "].compactMap({ summary.range(of: $0, options: .backwards) }).max(by: { $0.lowerBound < $1.lowerBound })
    else { return (summary, nil) }
    let place = summary[cut.lowerBound...].dropFirst()
    return (String(summary[..<cut.lowerBound]), place.prefix(1).uppercased() + place.dropFirst())
  }

  /// A part of the sidebar that hides, by name ("Add favorites", "New Page row"), for hide and show: not when the name
  /// is a command already on a bar (New page as one of the person's buttons is that button).
  func sidebarPart(_ text: String) -> ButtonLayout.Part? {
    guard let part = ButtonLayout.Part.named(text) else { return nil }
    if let app = try? app, let id = try? command(text),
       ButtonLayout.Place.allCases.contains(where: { app.preferences.buttonLayout.items($0).contains(.command(id)) }) {
      return nil
    }
    return part
  }

  /// A drawn draft the layout now names (Dew Agent's `make_icon`) becomes the person's: kept in the library, and so synced,
  /// before the icon that names it. An Undo of the icon leaves the symbol (it's small, and a redo or another Mac may name
  /// it); past 200, unused ones go (`BrowserLibrary.trimDrawnSymbols`).
  static func keepDrawnDrafts(in layout: ButtonLayout, app: AppState) {
    for case .custom(let text) in layout.icons.values {
      guard let id = DrawnSymbol.id(from: text), DrawnSymbolCatalog.isDraft(id), let draft = DrawnSymbolCatalog.symbol(id) else { continue }
      if case .success = app.library.keepDrawnSymbol(draft) { DrawnSymbolCatalog.removeDrafts([id]) }
    }
  }

  /// A button by name: a built-in ("downloads", "Side page"), "space", or a command (its id or title, as `dew run` takes
  /// it); a built-in's own command (Lazy Search, copy link…) is that built-in. `adding`: a command must be one that can be
  /// a button here (the command bar offers it, as Customize Buttons's search does). `place`: where it's for. On page rows
  /// "pin", "done", "check", "options" and "more" are the row's own; elsewhere a command by that name comes first, and
  /// the row's own only when no command has it, or (not adding) that command's button isn't anywhere.
  func buttonItem(_ text: String, adding: Bool = false, place: ButtonLayout.Place? = nil) throws -> ButtonLayout.Item {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if trimmed.lowercased() == "space" { return .newSpace }
    if let b = ButtonLayout.BuiltIn.named(trimmed, onPageRow: place == .pageRow) { return .builtIn(b) }
    let rowOwn = place == nil ? ButtonLayout.BuiltIn.named(trimmed, onPageRow: true) : nil
    let raw = trimmed.hasPrefix(ButtonLayout.Item.commandPrefix) ? String(trimmed.dropFirst(ButtonLayout.Item.commandPrefix.count)) : trimmed
    let id: CommandID
    do { id = try command(raw) } catch {
      if let rowOwn { return .builtIn(rowOwn) }
      throw error
    }
    // A bar's built-in by its command; the sidebar rows' own (Clear, Tidy, New, the workspaces) are named by their names,
    // so their commands can be buttons of the person's anywhere else.
    if let b = ButtonLayout.BuiltIn.allCases.first(where: { $0.command == id && ButtonLayout.Place.bars.contains($0.defaultPlace) }) {
      return .builtIn(b)
    }
    let item = ButtonLayout.Item.command(id)
    let placed = ButtonLayout.Place.allCases.contains { (try? app.preferences.buttonLayout.items($0).contains(item)) == true }
    if !adding, !placed, let rowOwn { return .builtIn(rowOwn) }
    if adding, !placed {
      let env = try env
      guard !id.rawValue.hasPrefix("doc."), id != .editButtons, env.row(id) != nil else {
        throw Failure("\(env.row(id)?.title ?? id.rawValue) can't be a button here: it doesn't run in this window")
      }
    }
    return item
  }
}
