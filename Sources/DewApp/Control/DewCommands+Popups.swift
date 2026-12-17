import AppKit
import DewCore

/// Pop-ups and Peeks as pages of their own for agents (`TabRuntime.AgentPopup`): `dew tabs` lists them under their opener,
/// `--tab popup-<id>` names one for the commands that work in it (`tab(_:popups:)`), and a step that opened one says so.
extension DewCommands {
  /// The pop-ups and Peeks over `summary`'s page an agent can name (none for a pop-up itself: they're listed with its
  /// opener's).
  func popups(over summary: TabSummary) -> [TabRuntime.AgentPopup] {
    guard summary.popup == nil, let app = try? app, let tab = app.library.tab(withID: summary.id) else { return [] }
    return app.runtime.agentPopups(of: tab).filter { !HiddenFromAgents.hides($0.handle.state.url) }
  }

  /// `dew tabs`' rows for the pop-ups over `t`, under its row: their ref where a page's id goes, and their kind.
  func popupRows(over t: TabSummary, app: AppState) -> [(row: [String], data: [String: Any])] {
    let depth = Self.depth(of: t, in: app) + 1
    return popups(over: t).map { popup in
      let kind = popup.isPeek ? "Peek" : "pop-up"
      let ref = "popup-\(popup.id.rawValue)"
      let state = popup.handle.state
      let title = String(repeating: "  ", count: depth) + kind + " · " + Self.clip(state.title.isEmpty ? "Untitled" : state.title, 40)
      let data: [String: Any] = ["id": ref, "kind": popup.isPeek ? "peek" : "popup", "opener": t.id.uuidString, "title": state.title,
                                 "url": orNull(state.url?.absoluteString), "loading": state.isLoading]
      return (["", ref, title, Self.clip(state.url?.absoluteString ?? "", 50), kind], data)
    }
  }

  /// One line naming pop-ups, for what a command says (`opened` for those a step opened).
  static func popupLine(_ popups: [TabRuntime.AgentPopup], opened: Bool) -> String? {
    guard !popups.isEmpty else { return nil }
    let named = popups.map { popup in
      let host = popup.handle.state.url?.host(percentEncoded: false) ?? "a blank page"
      return "popup-\(popup.id.rawValue) (\(popup.isPeek ? "Peek, " : "")\(host))"
    }
    let ref = "popup-\(popups[0].id.rawValue)"
    let what = popups.count == 1 ? (popups[0].isPeek ? "a Peek" : "a pop-up") : "\(popups.count) pop-ups"
    return (opened ? "opened \(what) over the page: " : "\(what) open over this page: ") + named.joined(separator: ", ")
      + " (dew snapshot --tab \(ref) reads it)"
  }

  /// What was over a page before a step (`popupsBefore`): its pop-ups, and how many windows pages had asked for.
  struct PopupsBefore {
    var ids: Set<BrowserID>
    var opens: Int
  }

  /// `output` with the pop-ups a step on `summary` opened (not there `before`), said and in its data. Chromium hands a
  /// pop-up over a moment after the page asked for it (`TabRuntime.windowOpens`, counted in the engine's ask, before the
  /// input's answer): only a step during which a page asked for one looks once more after a short wait.
  func notingOpenedPopups(_ output: Output, on summary: TabSummary, before: PopupsBefore) async -> Output {
    let opener = summary.opener
    var opened = popups(over: opener).filter { !before.ids.contains($0.id) }
    if opened.isEmpty, let app = try? app, app.runtime.windowOpens != before.opens {
      try? await Task.sleep(for: Self.popupHandOverWait)
      opened = popups(over: opener).filter { !before.ids.contains($0.id) }
    }
    guard let line = Self.popupLine(opened, opened: true) else { return output }
    var output = output
    output.text += "\n" + line
    if var data = output.data as? [String: Any] {
      data["openedPopups"] = opened.map { "popup-\($0.id.rawValue)" }
      output.data = data
    }
    return output
  }

  /// How long a step looks again for a pop-up it opened.
  static var popupHandOverWait: Duration = .milliseconds(60)

  /// The pop-ups over `summary`'s page now, and the windows asked for so far: what a step compares with after
  /// (`notingOpenedPopups`).
  func popupsBefore(_ summary: TabSummary) -> PopupsBefore {
    PopupsBefore(ids: Set(popups(over: summary.opener).map(\.id)), opens: (try? app)?.runtime.windowOpens ?? 0)
  }

  /// `output` saying which pop-ups are open over the page it read (`snapshot`, `text`).
  func notingOpenPopups(_ output: Output, on summary: TabSummary) -> Output {
    guard let line = Self.popupLine(popups(over: summary), opened: false) else { return output }
    var output = output
    output.text += "\n" + line
    if var data = output.data as? [String: Any] {
      data["popups"] = popups(over: summary).map { "popup-\($0.id.rawValue)" }
      output.data = data
    }
    return output
  }
}
