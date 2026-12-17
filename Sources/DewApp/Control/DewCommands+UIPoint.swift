import AppKit
import DewCore

/// `dew point --ui`: an agent points at one of Dew's own controls, by its
/// anchor (`UIAnchors.catalog`), drawn by `UIPointPlayer`. It never opens anything to reach it: a control that isn't on
/// screen is answered with where it is and the command that shows it. A bare `dew point --ui` lists the anchors.
extension DewCommands {
  func pointAtUI(_ args: DewArguments) async throws -> Output {
    let window = try uiPointWindow(args)
    guard let given = args.positionals.first else { return listUIAnchors(in: window) }
    for option in ["at", "id"] where args[option: option] != nil { throw Failure("--ui takes a label or --note, --for, and --window or --tab", code: 2) }
    for option in ["arrow", "site"] where args.has(option) { throw Failure("--ui takes a label or --note, --for, and --window or --tab", code: 2) }
    let caller = DewCaller.current
    let key = caller?.key ?? .anonymous

    // The anchor, as it's called now, its page filled in.
    let current = UIAnchors.current(given.replacingOccurrences(of: "@front", with: window.mainPaneTab?.id.uuidString ?? "@front"))
    var anchor = current.id
    let was = current.was
    if anchor.hasPrefix("tabRow."), let dot = anchor.lastIndex(of: "."), anchor.index(after: dot) < anchor.endIndex {
      let page = try tab(String(anchor[anchor.index(after: dot)...]))
      try await requireAgentAccess(to: page)
      anchor = String(anchor[...dot]) + page.id.uuidString
    }
    guard UIAnchors.describe(anchor) != nil else {
      throw Failure("no control called \(given) (closest: \(UIAnchors.closest(given).joined(separator: ", "))); dew point --ui lists them", code: 2)
    }
    if let why = UIAnchors.personOnly(anchor) {
      throw Failure("only the person uses \(UIAnchors.name(anchor) ?? anchor) (\(why)): agents can't point at it", code: DewPermissionPrompts.personOnlyCode)
    }
    if UIPointPlayer.isAsking(window) {
      throw Failure("the person is answering a question in that window", code: DewPermissionPrompts.personOnlyCode)
    }
    if NSApp.windows.contains(where: { $0 is HTMLFullscreenWindow && $0.isVisible }) {
      throw Failure("a page is full screen, so Dew's controls are hidden")
    }

    let note = args[option: "note"]
    let label = args.positionals.count > 1 ? args.rest(from: 1) : nil
    if note != nil, label != nil { throw Failure("a label or a --note, not both", code: 2) }
    let text = try note.map { try Self.checked(AgentPointing.text($0, limit: AgentPointing.noteLimit, what: "note")) }
      ?? label.map { try Self.checked(AgentPointing.text($0, limit: AgentPointing.labelLimit, what: "label")) }
    let life = try Self.checked(UIPointing.life(args[option: "for"]))

    // On screen, or in a hidden top bar or sidebar, which shows while it's up. Nothing is opened to reach it.
    guard let main = window.window else { throw Failure("that window isn't open") }
    let hidden = DewUIPointer.hiddenChrome(anchor, app: window)
    guard DewUIPointer.locate(anchor, main: main) != nil || hidden.topBar || hidden.sidebar else {
      let place = UIAnchors.whereIs(anchor)
      throw Failure("\(UIAnchors.name(anchor) ?? anchor) isn't on screen: it's \(place.place)\(place.shows.map { " (\($0) shows it)" } ?? "")")
    }
    // Never Dew's accent or a name that passes for Dew's (`UIPointing`): an agent's box is plainly the agent's.
    let isDewAgent = DewCaller.isDewAgent(key)
    let color = isDewAgent ? GuideMarkModel.dewAgent : UIPointing.color(caller?.color).color
    let agent = UIPointing.shownName(Self.author(caller), isDewAgent: isDewAgent)
    switch UIPointPlayer.shared.put(key, in: window, anchor: anchor, text: text, note: note != nil, agent: agent,
                                    color: color, life: life) {
    case .full: throw Failure("\(UIPointing.perWindow) things are pointed out in that window already")
    case .placed(let replaced):
      var line = "pointed out \(anchor)\(text.map { " \"\($0)\"" } ?? "") for \(Int(life)) s"
      if let was { line += "\n\(was) is now called \(anchor)" }
      return Output(line, data: ["anchor": anchor, "seconds": life, "replaced": replaced, "window": windowNumber(window),
                                 "renamedFrom": orNull(was)])
    }
  }

  /// The window a UI point goes in: `--window n` (as `dew windows` numbers them), the window showing `--tab`'s page, the
  /// agent session's own, else the one in front. A page in a mini-window is refused: its controls aren't anchors.
  func uiPointWindow(_ args: DewArguments) throws -> AppState {
    let app = try app
    let open = app.allWindows
    if let n = args[option: "window"] {
      guard let index = Int(n), index >= 1, index <= open.count else { throw Failure("no window \(n) (dew windows lists them)") }
      return open[index - 1]
    }
    if let ref = args[option: "tab"] {
      let page = try tab(ref)
      if app.effects.miniWindowTabs.contains(where: { $0.id == page.id }) { throw Failure("that page is in a mini-window: its controls can't be pointed at yet") }
      return open.first { $0.currentWorkspace?.id == page.workspaceID } ?? app.activeApp
    }
    if let session = sessionWorkspace, let own = open.first(where: { $0.currentWorkspace?.id == session.id }) { return own }
    return app.activeApp
  }

  func windowNumber(_ window: AppState) -> Int {
    ((try? app)?.allWindows.firstIndex { $0 === window } ?? 0) + 1
  }

  /// Every anchor an agent may point at, with its line and whether it's on screen in `window` now.
  func listUIAnchors(in window: AppState) -> Output {
    let main = window.window
    let entries = UIAnchors.pointableCatalog
    var lines: [String] = []
    var rows: [[String: Any]] = []
    for entry in entries {
      let onScreen: Bool? = entry.isPattern ? nil : main.map { DewUIPointer.locate(entry.id, main: $0) != nil }
      lines.append("\(entry.id)\(onScreen == true ? "  (on screen)" : "")  \(entry.description)")
      rows.append(["id": entry.id, "description": entry.description, "onScreen": orNull(onScreen)])
    }
    return Output(lines.joined(separator: "\n"), data: rows)
  }
}
