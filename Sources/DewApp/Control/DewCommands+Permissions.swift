import AppKit
import DewCore

/// Per-agent, per-site permission (`AgentPermissions`): what each command that reads or acts on a
/// page's content checks first. Commands that don't touch a page's content (pages and workspaces, status, settings,
/// help, opening and navigating) don't ask.
extension DewCommands {
  /// Exit status when the person didn't allow it (said no, or closed the question).
  static let notAllowedCode: Int32 = 7
  /// Exit status when the person hasn't answered yet: the question stays open in Dew for a while; try again.
  static let unansweredCode: Int32 = 8

  /// Waits until the caller may read and act on this page's site, asking the person the first time. The page can move
  /// while the person is asked (a redirect, another command's `navigate`): its site is read again after, and asked
  /// about again when it changed, so the command never runs on a site nobody allowed. Returns the site allowed (nil
  /// when nothing was asked).
  /// A pop-up or Peek (`--tab popup-<id>`) needs its opener's site too: it acts for its opener (`window.opener`,
  /// `postMessage`), so a page nobody allowed isn't reached through its pop-up. Then its own, by its address now.
  @discardableResult
  func requireAgentAccess(to summary: TabSummary, for kind: AgentGrant.Kind = .control) async throws -> String? {
    if let popup = summary.popup {
      try await requireAgentAccess(to: summary.opener, for: kind)
      // The opener's check noted its site under the page: the pop-up's own is what its input and scripts are held to.
      // Then every pop-up or Peek between them (a Peek's page's pop-up acts for the Peek's site too).
      if isAsking {
        for id in popup.via {
          guard let between = (try? app)?.runtime.agentPopup(id)?.handle else { continue }
          try await requireAgentAccess(toSite: await popupSite(between), for: kind)
        }
      }
    }
    // Not asking (dev copies, test runs): only a password manager's own pages ask, by the page's address alone. The
    // page's site now is what its input and scripts are held to (`notePageSite`).
    try refusePageForOutsideAgent(pageSiteNow(summary))
    guard isAsking || showsPasswordManager(summary) else {
      notePageSite(summary, pageSiteNow(summary))
      return nil
    }
    var site = await currentSite(of: summary)
    for _ in 0..<5 {
      // The person may have moved the page to another thread in Agents meanwhile.
      try refuseOtherThreadsPage(summary.id)
      guard let checked = site else {
        // Nothing to ask about (a blank page): it's held to that, so it never becomes an extension's page unasked.
        notePageSite(summary, nil)
        return nil
      }
      try await requireAgentAccess(toSite: checked, for: kind)
      site = await currentSite(of: summary)
      try refuseOtherThreadsPage(summary.id)
      if site == checked {
        notePageSite(summary, checked)
        return checked
      }
    }
    throw Failure("the page kept going to other sites while Dew asked the person; try again")
  }

  /// The site a page shows now (`AgentSite.site`). A blank page a site opened (`window.open()`, `about:srcdoc`) shares
  /// that site's origin and can reach its opener, so it's asked about as that site.
  func currentSite(of summary: TabSummary) async -> String? {
    let browser = liveBrowser(summary)
    let url = browser?.state.url ?? summary.url
    if let site = AgentSite.site(of: url) { return site }
    // With its dialog open a page answers nothing; the command won't start then anyway (`answering`).
    guard url?.scheme?.lowercased() == "about", let browser else { return nil }
    // One with its dialog open answers nothing, but a screenshot would show it: asked about as an unknown page.
    guard pageDialog(of: summary) == nil else { return AgentSite.unloadedPage }
    return await blankPageSite(browser)
  }

  /// The site whose origin a blank page has (`self.origin`): nil for a truly blank one ("null"); one that doesn't say
  /// within 2 s (busy) is asked about as an unknown page rather than let through.
  func blankPageSite(_ browser: any BrowserHandle) async -> String? {
    let answered = await withCheckedContinuation { (continuation: CheckedContinuation<String??, Never>) in
      let once = Once(continuation)
      Task { @MainActor [self] in once.resume(.some((try? await evaluate(browser, "self.origin")) as? String)) }
      Task { @MainActor in
        try? await Task.sleep(for: .seconds(2))
        once.resume(.none)
      }
    }
    guard let origin = answered ?? nil else { return AgentSite.unloadedPage }
    return origin == "null" ? nil : AgentSite.site(of: URL(string: origin))
  }

  /// Whether this Dew asks agents at all (`AgentPermissions.asks`): not in dev copies and test runs, where none of the
  /// checks (or their probes of blank pages) run.
  var isAsking: Bool { delegate?.agentPermissions?.asks == true }

  /// Whether a page shows a password manager's own pages (`AgentSite.isPasswordManager`): they always ask.
  func showsPasswordManager(_ summary: TabSummary) -> Bool {
    pageSiteNow(summary).map(AgentSite.isPasswordManager) ?? false
  }

  /// A page's site by its address now (no probe of a blank page's origin).
  func pageSiteNow(_ summary: TabSummary) -> String? {
    AgentSite.site(of: liveBrowser(summary)?.state.url ?? summary.url)
  }

  /// The browser showing `summary` now, without loading it: a pop-up's own (`--tab popup-<id>`), else the page's. Nil for
  /// a pop-up that closed: nothing is asked about it, and the command fails at `browser(_:)`.
  func liveBrowser(_ summary: TabSummary) -> (any BrowserHandle)? {
    guard let app = try? app else { return nil }
    if let popup = summary.popup { return app.runtime.agentPopup(popup.browser)?.handle }
    return (try? browserTab(summary)).flatMap { app.runtime.browser(for: $0) }
  }

  /// A file on this Mac or extension management, for an outside agent: refused before anything is asked or an old answer
  /// counts (`OutsideAgentAccess.pageRefusal`). Dew Agent's own steps keep their files answer.
  func refusePageForOutsideAgent(_ site: String?) throws {
    guard Self.fromAgent, !Self.isDewAgentCall, let refusal = OutsideAgentAccess.pageRefusal(site) else { return }
    throw Failure(refusal, code: Self.notAllowedCode)
  }

  func requireAgentAccess(toSite site: String?, for kind: AgentGrant.Kind = .control) async throws {
    try refusePageForOutsideAgent(site)
    guard let site, let permissions = delegate?.agentPermissions, permissions.asks || AgentSite.isPasswordManager(site) else { return }
    let wants = AgentQuestion.wants(kind, site)
    // Every command from the socket has a caller (`DewControlServer`). One without (run in-process, or from a task that
    // lost its task-locals) isn't let through on that account.
    guard let caller = Self.caller else { throw Failure("Dew doesn't know who is asking, so it can't let this \(kind == .tools ? "use tools from" : "read or control") \(site)") }
    let notice = Self.notice ?? { _ in }
    // A hub session's ask goes to its chat in Agents; one whose chat was archived or deleted meanwhile is
    // over, never a dialog in the front window instead.
    let thread = try askThread()
    // A password manager's popup centered in the front window hides the card there: no question queued behind it (to
    // come up later, about something the person no longer remembers). A hub session's goes to its chat, never hidden.
    // Not named: the agent may be asking about another site, and which manager the person uses is theirs.
    if thread == nil, passwordManagerPopupHidesCards(), permissions.store.access(for: caller, site: site, kind: kind) == .ask {
      throw Failure("Your password manager is open in this window. Try again after it's closed.", code: Self.unansweredCode)
    }
    // Waiting for the person's answer: their clicks meanwhile are theirs (`AgentInput.outside`).
    // Dew Agent's own read after a step (`automaticRead` below) never asks: what the person said before, or nothing.
    let automatic = AgentPermissions.isDewAgent(caller) && AppExtras.commandLine?.automaticRead == true
    let outcome = await AgentInput.outside({ await permissions.access(for: caller, site: site, kind: kind, thread: thread, asksPerson: !automatic,
                                                                      notice: { notice($0) }) })
    if automatic, outcome != .allowed {
      throw Failure("not read: Dew reads a page after a step only where Dew Agent may already \(wants)", code: Self.notAllowedCode)
    }
    if AgentPermissions.isDewAgent(caller), let refusal = AppExtras.commandLine?.dewAgentRefusal(outcome, wants: wants, site: site) {
      throw refusal
    }
    switch outcome {
    case .allowed: return
    case .denied:
      throw Failure("""
        the person didn't allow \(caller.name) to \(wants). Don't retry: ask them to allow it, \
        or to remove the answer in Dew's Settings › \(PreferencesCategory.agentAccessHost.name) › Agent access
        """, code: Self.notAllowedCode)
    case .closed:
      throw Failure("""
        the person closed Dew's question without answering, so \(caller.name) may not \(wants) this time. \
        Ask them before trying again
        """, code: Self.notAllowedCode)
    case .unanswered:
      throw Failure("""
        Dew asked the person to let \(caller.name) \(wants) and they haven't answered yet. The question stays \
        open in Dew for \(Int(AgentPermissions.openWithoutWaiters / 60)) minutes: ask them to answer it, then try again
        """, code: Self.unansweredCode)
    }
  }

  /// Where the caller's ask goes: its hub session's chat while that's kept and not archived (`sessionThread`), nil for
  /// the front window's dialog (no session, or a session of a workspace). A hub session whose chat is gone is refused.
  func askThread() throws -> UUID? {
    try AppExtras.commandLine?.askThread(self)
  }

  /// Answering a question a page asked (its alert, its request for the camera) acts on that page's site.
  func requireAgentAccess(toQuestion modal: ModalPresenter.Modal, in presenter: ModalPresenter) async throws {
    let origin: URL?
    switch modal {
    case .jsDialog(let r, _): origin = r.origin
    case .permission(let r, _): origin = r.origin
    case .mediaCapture(let r, _, _): origin = r.origin
    case .httpAuth(let r): origin = r.origin
    // Opening another app from the page acts for its site as a click there would.
    case .externalProtocol(let r): origin = r.origin
    case .fileAccess(let r): origin = r.origin
    // Picking a device gives the page's site the device.
    case .deviceChooser: origin = nil
    // Canceling a site's passkey request acts on the page it's over.
    case .passkey, .fillAsk: origin = nil
    case .confirmation, .popup, .whatsNew: return
    case .agentPermission, .agentSwitch, .agentFiles: throw agentQuestionIsOpen()
    case .setupPreview: throw setupPreviewIsOpen()
    }
    let asksForItsPage: Bool
    switch modal {
    case .externalProtocol, .deviceChooser, .passkey: asksForItsPage = true
    default: asksForItsPage = false
    }
    if case .deviceChooser = modal, presenter.asker(of: modal).flatMap({ try? app.tab($0) }) == nil {
      throw Failure("Dew can't tell which page this device chooser is for, so it doesn't answer it from here: the person does, in Dew")
    }
    if asksForItsPage, origin == nil, let asker = presenter.asker(of: modal), let page = try app.tab(asker) {
      // A link with no initiator to go by, or a device chooser: the page it's over.
      try await requireAgentAccess(to: page)
    } else {
      try await requireAgentAccess(toSite: AgentSite.site(of: origin))
    }
    // The answer is still wanted (the person may have answered while the agent waited).
    guard presenter.owns(modal.id) else { throw Failure("that question was answered meanwhile") }
  }

  /// What a window's screenshot shows: its pages (main, and the split screen's side) and the popups and Peeks over them.
  /// The person may answer slowly while the window goes on (another page in front, a page elsewhere, a popup): asked
  /// again until what it shows held still through the questions.
  /// The site of the extension popup drawn in the window that was asked about, nil for none: its capture holds no other
  /// (`windowImage`'s `popup`).
  @discardableResult
  func requireAgentAccess(toPagesIn window: AppState) async throws -> String? {
    guard isAsking else {
      // Not asking (dev copies, test runs): each page's site noted for its checks, and a password manager's own pages
      // (a page, or its popup drawn in the window) still ask.
      for id in [window.primaryTabID, window.secondaryTabID].compactMap({ $0 }) {
        if let summary = window.tab(id) { try await requireAgentAccess(to: summary) }
      }
      let popup = extensionPopupSite(in: window)
      if let popup { try await requireAgentAccess(toSite: popup) }
      return popup
    }
    for _ in 0..<5 {
      let before = showing(window)
      for id in [window.primaryTabID, window.secondaryTabID].compactMap({ $0 }) {
        if let summary = window.tab(id) { try await requireAgentAccess(to: summary) }
      }
      for case .popup(let handle, _) in window.cards.shownInWindow {
        try await requireAgentAccess(toSite: await popupSite(handle))
      }
      // An extension's popup drawn in the window (docked in its side panel, or the centered card), its own page.
      let popup = extensionPopupSite(in: window)
      if let popup { try await requireAgentAccess(toSite: popup) }
      if showing(window) == before { return popup }
    }
    throw Failure("the window kept changing while Dew asked the person; try again")
  }

  /// The window's pages and popups, and where each is.
  private func showing(_ window: AppState) -> [String] {
    let pages = [window.primaryTabID, window.secondaryTabID].compactMap { $0 }.map { id in
      let url = window.library.tab(withID: id).flatMap { window.runtime.browser(for: $0)?.state.url } ?? window.tab(id)?.url
      return "\(id) \(url?.absoluteString ?? "")"
    }
    var popups: [String] = []
    for case .popup(let handle, _) in window.cards.shownInWindow { popups.append("popup \(handle.state.url?.absoluteString ?? "")") }
    if let site = extensionPopupSite(in: window) { popups.append("extension popup \(site)") }
    return pages + popups
  }

  /// Whether a password manager's popup is centered in the front window (a modal there: the agent question's card
  /// can't show over it).
  func passwordManagerPopupHidesCards() -> Bool {
    guard let front = try? app, let popup = front.extensions?.popup, popup.placement == .center, let handle = popup.handle,
          let shown = delegate?.services?.windows.controller(of: front)?.window, handle.view.window === shown else { return false }
    return AgentSite.isPasswordManager("chrome-extension://\(popup.extensionID)")
  }

  /// The site of an extension's popup drawn in this window, which its screenshot shows: docked in the side panel or the
  /// centered card. One hanging from the toolbar is a panel of its own, outside the window's picture.
  func extensionPopupSite(in window: AppState) -> String? {
    guard let popup = window.extensions?.popup, let handle = popup.handle,
          let shown = delegate?.services?.windows.controller(of: window)?.window, handle.view.window === shown else { return nil }
    return AgentSite.site(of: handle.state.url) ?? "chrome-extension://\(popup.extensionID)"
  }

  /// `dew ui` input at a window point: the page under it, when it lands on one.
  func requireAgentAccess(at point: NSPoint, in window: NSWindow) async throws {
    // From the frame view, as a click goes: the toast layer sits beside the content view there (`ToastLayer`).
    guard let hit = (window.contentView?.superview ?? window.contentView)?.hitTest(point) else { return }
    try await requireAgentAccess(toPageHolding: hit, in: window)
  }

  /// `dew ui type` / `key`: a page when it has the window's keyboard, not Dew's own fields.
  func requireAgentAccessForKeys(in window: NSWindow) async throws {
    guard let responder = window.firstResponder as? NSView, !(responder is NSTextView) else { return }
    try await requireAgentAccess(toPageHolding: responder, in: window)
  }

  /// The page whose view holds `view`: one of the window's pages, a popup or Peek over them. A page view Dew can't tell
  /// the page of is refused, rather than let through.
  func requireAgentAccess(toPageHolding view: NSView, in window: NSWindow) async throws {
    guard isAsking else { return }
    guard let state = windowState(of: window) else {
      if Self.isPageView(view) { throw Failure("that's a page Dew can't name, so dew can't click or type in it") }
      return
    }
    for id in [state.primaryTabID, state.secondaryTabID].compactMap({ $0 }) {
      guard let summary = state.tab(id), let tab = try? browserTab(summary), let page = state.runtime.browser(for: tab)?.view else { continue }
      if view === page || view.isDescendant(of: page) { try await requireAgentAccess(to: summary); return }
    }
    if let popup = state.popupModalBrowser(containing: view) {
      return try await requireAgentAccess(toSite: await popupSite(popup))
    }
    if Self.isPageView(view) { throw Failure("that's a page Dew can't name, so dew can't click or type in it") }
  }

  /// In a page's view (the engine's host view, `DewHostView`), or Dew's own UI.
  static func isPageView(_ view: NSView) -> Bool {
    var current: NSView? = view
    while let v = current {
      if NSStringFromClass(Swift.type(of: v)).contains("DewHostView") { return true }
      current = v.superview
    }
    return false
  }

  /// A popup's or Peek's site. A blank one a site opened is that site's (as `currentSite`); one that won't say (busy,
  /// or asking something of its own) is asked about as an unknown page rather than let through.
  func popupSite(_ popup: any BrowserHandle) async -> String? {
    if let site = AgentSite.site(of: popup.state.url) { return site }
    guard popup.state.url == nil || popup.state.url?.scheme?.lowercased() == "about" else { return nil }
    return await blankPageSite(popup)
  }

  func windowState(of window: NSWindow) -> AppState? {
    guard let app = try? app else { return nil }
    return app.allWindows.first { delegate?.services?.windows.controller(of: $0)?.window === window }
  }

  /// The command bar opens a `javascript:` address in the page it edits (or the main or side page), where it runs: a
  /// click, and each Return, with that text in the bar at that moment asks about those pages' sites, as
  /// `dew navigate javascript:` does. A page Dew can't find is refused, not let through.
  func requireAgentAccessForCommandBarScript() async throws {
    guard isAsking, let app = try? app, let bar = app.commandSystem?.currentLazySearchModel,
          bar.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("javascript:") else { return }
    for id in bar.replaceablePageIDs {
      guard let page = app.tab(id) else { throw Failure("Dew can't tell which page the command bar's javascript: address would run in, so it wasn't sent") }
      try await requireAgentAccess(to: page)
    }
  }

  /// While Dew asks the person about an agent, nothing from `dew` may drive Dew's own UI, where it could answer.
  func requireNoAgentQuestion() throws {
    if delegate?.agentPermissions?.hasOpenQuestion == true { throw agentQuestionIsOpen() }
  }

  /// Set Up with Dew's preview: Apply is the person's (a floor: never an agent's, never auto mode).
  func setupPreviewIsOpen() -> Failure {
    Failure("Set Up with Dew's preview is the person's: only they apply it, change it or say not now", code: AgentExit.asking)
  }

  func agentQuestionIsOpen() -> Failure {
    Failure("Dew is asking the person whether an agent may control a site (or use its tools), and only they can answer. Dew's own UI takes no clicks or keys from dew until then")
  }
}

/// Resumes a continuation with whichever answer comes first (`blankPageSite`: the page, or the time limit).
@MainActor
private final class Once<Value: Sendable> {
  private var continuation: CheckedContinuation<Value, Never>?
  init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }
  func resume(_ value: Value) {
    continuation?.resume(returning: value)
    continuation = nil
  }
}
