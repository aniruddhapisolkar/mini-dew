import DewCore
import Foundation
import AppKit

/// `dew dialog` over a certificate warning (Chrome's model): there's no card to answer, so a page
/// showing one (or a Peek or pop-up over it) is the question. `accept` is its Continue anyway, never on a host that only
/// allows secure connections and never through `dew mcp`'s agent tool; `dismiss` is its Go back. Both act for the
/// failing site, so the person's grant for it is asked first, as for a click on the warning
/// (`requireAgentAccessToCertificateWarnings`).
extension DewCommands {
  @MainActor struct CertificateWarning {
    let tab: BrowserTab
    /// The Peek or pop-up showing it over `tab`, or nil for the page's own.
    let popup: (any BrowserHandle)?
    let error: LoadError

    var url: URL? { error.failedURL ?? (popup == nil ? tab.url : nil) }
  }

  /// The warnings an agent can reach: `page`'s, else those of the pages on screen (in a session, only its own), the
  /// front window's first.
  func certificateWarnings(_ app: AppState, page: TabSummary?) -> [CertificateWarning] {
    let tabs: [BrowserTab]
    if let page {
      tabs = app.library.tab(withID: page.id).map { [$0] } ?? []
    } else {
      let shown = app.allWindows.flatMap { $0.windowVisibleTabs + $0.effects.miniWindowTabs }
      let workspace = sessionWorkspace
      tabs = shown.filter { workspace == nil || $0.workspace === workspace }
    }
    var seen = Set<UUID>()
    return tabs.filter { seen.insert($0.id).inserted }.flatMap { tab in
      var found = app.runtime.popupCertificateWarnings(over: tab).map { CertificateWarning(tab: tab, popup: $0.popup, error: $0.error) }
      if let error = tab.liveState.loadState.error, ErrorPageContent.NetError.certErrors.contains(error.code) {
        found.append(CertificateWarning(tab: tab, popup: nil, error: error))
      }
      return found
    }
  }

  func noWayPast(_ warning: CertificateWarning, _ app: AppState) -> Bool {
    if let popup = warning.popup { return app.runtime.certificateErrorHasNoWayPast(popup, url: warning.url) }
    return app.runtime.certificateErrorHasNoWayPast(warning.tab, url: warning.url)
  }

  func warningName(_ warning: CertificateWarning, _ app: AppState) -> String {
    let host = warning.url?.host() ?? "a site"
    return "certificate warning on \(host)\(noWayPast(warning, app) ? " (it only allows secure connections: no way past)" : "")"
  }

  /// `dew dialog` with no card asking: the first warning in reach, listed or answered.
  func answerCertificateWarning(_ warning: CertificateWarning, verb: String?, others: Int, _ app: AppState) async throws -> Output {
    let name = warningName(warning, app)
    let site = AgentSite.site(of: warning.url)
    let data: [String: Any] = ["question": name, "kind": "certificate", "site": orNull(warning.url?.host()),
                               "page": warning.tab.id.uuidString, "noWayPast": noWayPast(warning, app)]
    guard let verb else {
      let also = others > 0 ? "\nalso: \(others) more certificate warning\(others == 1 ? "" : "s")" : ""
      return Output(name + also, data: ["question": name, "count": others + 1, "questions": [data]])
    }
    let accepts = ["accept", "allow", "ok", "yes"].contains(verb)
    guard accepts || ["dismiss", "deny", "cancel", "no"].contains(verb) else {
      throw Failure("a certificate warning takes dew dialog accept (Continue anyway) or dismiss (Go back)", code: 2)
    }
    if accepts, let why = OutsideAgentAccess.refusal(.certificateWarning, fromAgent: Self.fromAgent, fullAccess: agentsFullAccess) {
      throw Failure("\(why) (\(name)); dew dialog dismiss goes back")
    }
    if let open = presence.question(on: warning.tab.id) {
      throw Failure("the person has this page: \(open.label) asked them \"\(Self.clip(open.message, 40))\" and the answer isn't in yet",
                    code: AgentExit.asking)
    }
    if let summary = app.tab(warning.tab.id), try await waitForPerson(summary) != nil,
       !certificateWarnings(app, page: summary).contains(where: { $0.error == warning.error }) {
      throw Failure("the person answered it while they had the page: \(name)")
    }
    try await requireAgentAccess(toSite: site)
    // The warning is still there (the person may have answered while the agent waited).
    guard let current = certificateWarnings(app, page: app.tab(warning.tab.id)).first(where: {
      $0.error == warning.error && ($0.popup === warning.popup)
    }) else { throw Failure("that warning was answered meanwhile") }
    if accepts {
      if noWayPast(current, app) {
        throw Failure("this site only allows secure connections, so there's no way past its certificate warning (dew dialog dismiss goes back)")
      }
      if let popup = current.popup { app.runtime.continuePastCertificate(popup, url: current.url) } else {
        app.runtime.continuePastCertificate(current.tab, url: current.url)
      }
      return Output("accepted: \(name)")
    }
    if let popup = current.popup {
      app.runtime.leaveCertificateWarning(popup)
    } else {
      guard app.runtime.canGoBack(current.tab) else {
        throw Failure("this page has nowhere to go back to: its warning stays (dew navigate loads another address)")
      }
      app.runtime.goBack(current.tab)
    }
    return Output("dismissed: \(name)")
  }
}

/// A page showing Dew's error card or a certificate warning, for every other command (`AgentErrorCard`): reads get the
/// card, scripts and input are refused, and a page screenshot draws it. One check, the
/// runtime's (`TabRuntime.errorCard(shownBy:)`), for both engines: never the page under it.
extension DewCommands {
  /// The card `summary`'s page shows, if any.
  func errorCard(on summary: TabSummary) -> AgentErrorCard? {
    guard let app = try? app else { return nil }
    // A pop-up's own (`--tab popup-<id>`), never its opener's.
    if let popup = summary.popup { return app.runtime.agentPopup(popup.browser).flatMap { app.runtime.errorCard(shownBy: $0.handle) } }
    guard let tab = app.library.tab(withID: summary.id) else { return nil }
    return app.runtime.errorCard(on: tab)
  }

  /// The card `browser` (a page's, a Peek's or a pop-up's) shows, if any.
  func errorCard(shownBy browser: any BrowserHandle) -> AgentErrorCard? {
    (try? app)?.runtime.errorCard(shownBy: browser)
  }

  /// For a command that would run something in the page or send it input: refused while it shows a card (or is leaving
  /// one), before anything is asked of the person.
  func refuseUnderErrorCard(_ summary: TabSummary) throws {
    if let card = errorCard(on: summary) { throw Failure(card.refusal) }
  }

  /// The floor under every script and input `dew` sends a page (`evaluate`, `evaluateInDewWorld`, `send`): the same
  /// refusal, for a card that came up after the command began.
  func refuseUnderErrorCard(_ browser: any BrowserHandle) throws {
    if let card = errorCard(shownBy: browser) { throw Failure(card.refusal) }
  }

  /// The card's readout (`AgentErrorCard.readout`), for `summary`'s page: a refused local page's card as the app draws it
  /// (`LocalProjects.refusedCard`), and Continue anyway the person's for an agent while Full access is off, which can't go
  /// past a certificate warning then (`answerCertificateWarning`).
  func errorCardReadout(_ card: AgentErrorCard, on summary: TabSummary) -> AgentErrorCard.Readout {
    let personOnly = OutsideAgentAccess.refusal(.certificateWarning, fromAgent: Self.fromAgent, fullAccess: agentsFullAccess) != nil
    guard let app = try? app, let tab = app.library.tab(withID: summary.id) else {
      return card.readout(canGoBack: false, noWayPast: false, personOnly: personOnly)
    }
    return app.runtime.errorCardReadout(card, on: tab, personOnly: personOnly,
                                        local: app.localProjects.refusedCard(card.error, pageURL: tab.url))
  }

  /// For a command that reads the page (`text`, `html`, `snapshot`, `elements`): the card in the page's place, or nil
  /// when it shows none. One that's being left is refused: its next page isn't there yet.
  func readErrorCard(_ summary: TabSummary) throws -> Output? {
    guard let card = errorCard(on: summary) else { return nil }
    if card.leaving { throw Failure(card.refusal) }
    let readout = errorCardReadout(card, on: summary)
    return Output(readout.lines, data: ["page": summary.id.uuidString, "url": orNull(card.url?.absoluteString),
                                        readout.dataKey: readout.data])
  }

  /// `--wait` / `--settled` (and `dew wait`) on a page that ended on a card: said, with its ways out, in place of a
  /// settle the page can't give.
  func notingErrorCard(_ summary: TabSummary, _ output: Output) -> Output? {
    guard let card = errorCard(on: summary), !card.leaving else { return nil }
    let readout = errorCardReadout(card, on: summary)
    var output = output
    let ways = readout.waysOut.map { way in way.command.map { "\($0) (\(way.button))" } ?? "\(way.button): \(way.note ?? "")" }
      .joined(separator: ", ")
    let shows = readout.kind == .certificate ? "a certificate warning for \(readout.host)"
                                             : "Dew's error card for \(readout.host) (\(readout.title))"
    output.text += "\nthe page shows \(shows): \(ways)"
    var data = output.data as? [String: Any] ?? [:]
    data[readout.dataKey] = readout.data
    output.data = data
    return output
  }
}

// The page area's colors for an error card's picture (`DewCommands.pageImage`), from the AppKit palette.

extension DewCommands {
  /// `ErrorPage`'s: the palette's background, and Go back's accent (the side view's on a side page).
  static func warningColors(_ palette: Palette, side: Bool) -> AgentErrorCard.Readout.Colors {
    AgentErrorCard.Readout.Colors(background: palette.background, accent: side ? palette.accentAlt : palette.accent)
  }
}
