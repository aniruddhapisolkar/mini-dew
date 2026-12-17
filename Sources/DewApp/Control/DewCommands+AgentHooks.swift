import AppKit
import DewCore

/// A command's one answer: the first of the command's own and Stop's.
@MainActor
final class OneReply {
  private var continuation: CheckedContinuation<DewResponse, Never>?
  private var early: DewResponse?
  private var sent = false

  func wait(_ continuation: CheckedContinuation<DewResponse, Never>) {
    if let early { continuation.resume(returning: early) } else { self.continuation = continuation }
  }

  func send(_ response: DewResponse) {
    guard !sent else { return }
    sent = true
    if let continuation { continuation.resume(returning: response) } else { early = response }
  }
}

/// Agents as `dew`'s commands meet them: the marker on the pages a command acts on and the person's Stop
/// (`AgentPresence`), here; and in Dew's own build (`CommandLineExtras`) agents' sessions, their pointer and the person
/// taking a page over. Without that a command runs on the pages in front, with nobody to wait for.
extension DewCommands {
  /// Exit statuses of their own.
  enum AgentExit {
    /// The person stopped this agent or session in Dew; nothing runs until they resume it. (7 and 8 are the agent
    /// permission prompt's: not allowed, and not answered yet.)
    static let stopped: Int32 = 10
    /// `dew ask-human`: the person answered Can't.
    static let cant: Int32 = 11
    /// A question to the person is open: on this page (page commands), or anywhere (`dew ui`, `dew press`, which could
    /// otherwise answer it for them).
    static let asking: Int32 = 12
  }

  private var agents: (any CommandLineExtras)? { AppExtras.commandLine }
  var presence: AgentPresence { AgentPresence.shared }

  /// What a stopped caller may still run: nothing that acts. `catalog` is how `dew mcp` lists its tools, so a stopped
  /// agent's server still starts, and its calls say they're stopped (exit 10).
  static let allowedWhileStopped: Set<String> = ["help", "version", "status", "catalog"]

  /// What the agents' marks, questions and panel need of the app: showing a page, whether one is still open, and the
  /// menu bar's Agents item. Through the delegate, never `self`: the app's one `DewCommands` lives on the delegate
  /// (`AppDelegate.dewCommands`), while others may be made and dropped. Dew's own build then adds its own
  /// (`CommandLineExtras.install`), showing a page of the Agents hub in its thread.
  func installPresenceHooks() {
    presence.showPage = { [weak delegate] tabID in
      guard let delegate, let app = delegate.appState else { return }
      // A page in a mini-window: that window comes forward alone with its question's banner (`AgentPageOverlay` there),
      // as a pick in ⌥⌘N's bar does, and the main window stays where it is (behind the app the click was made over).
      if let tab = app.library.tab(withID: tabID), app.effects.miniWindows.isOpen(tab) {
        app.effects.miniWindows.bringForward(tabID: tabID)
        return
      }
      delegate.services?.windows.showActiveWindow()
      app.goToTab(tabID)
      NSApp.activate()
    }
    // A page closed (or waiting in undo) ends what waited on it.
    presence.pageIsOpen = { [weak delegate] tabID in
      guard let app = delegate?.appState else { return true }
      return app.library.tab(withID: tabID).map { !$0.liveState.pendingDeletion } ?? false
    }
    // Not for dev instances and test runs: the menu bar is the person's screen.
    if delegate?.options.isDevOrTestLaunch == false { AgentStatusItem.shared.install() }
  }

  /// Refuses a stopped caller's command (exit 10) before anything runs.
  func checkNotStopped(_ caller: DewCaller) throws {
    guard presence.isStopped(caller.allKeys), !Self.allowedWhileStopped.contains(caller.command) else { return }
    throw Self.stoppedFailure(caller)
  }

  /// While a question to the person is open, these could answer it for them (a click on Done, keys into its reply): a
  /// page's question, or in Dew's own build a card in a Dew Agent chat (Allow on "It pays.", Return on Done) for any caller
  /// but Dew Agent, or `other` (one of the hub's).
  func checkNoOpenQuestion(_ caller: DewCaller, args: DewArguments, other: String? = nil) throws {
    // A notice (Dew Agent's, while its chat is closed) has nothing on it to press.
    let pageAsks = presence.questions.values.contains { !$0.isNotice }
    let dewAgentAsks = !DewCaller.isDewAgent(caller.key) && presence.dewAgentIsAsking?() == true
    guard pageAsks || dewAgentAsks || other != nil else { return }
    // Dew's own UI, and picking (which takes the pointer): the person's while they answer. `ui state` only reads.
    let verb = args.positionals.first?.lowercased()
    let acts = caller.command == "press" || (caller.command == "ui" && verb != nil && verb != "state")
      || (caller.command == "picked" && args.has("pick"))
    guard acts else { return }
    let what = pageAsks ? "a question in Dew (dew ask-human)" : dewAgentAsks ? "Dew Agent's question in its chat" : other ?? ""
    throw Failure("the person is answering \(what): dew \(caller.command) waits until they have", code: AgentExit.asking)
  }

  static func stoppedFailure(_ caller: DewCaller) -> Failure {
    Failure("\(caller.label) was stopped in Dew by the person. Nothing runs until they resume it there (the agents menu in "
            + "the menu bar); ask them before trying again", code: AgentExit.stopped)
  }

  /// Runs a command as `caller`: `DewCaller.current` while it runs, in the panel, with Stop and its pages marked
  /// (`markedRun`); in Dew's own build in its session too.
  func run(as caller: DewCaller, _ body: @escaping @MainActor () async -> DewResponse) async -> DewResponse {
    if let agents { return await agents.run(self, as: caller, body) }
    if let outer = DewCaller.current, outer !== caller { caller.enclosing = outer }
    return await markedRun(as: caller, color: nil, body)
  }

  /// Runs a command as its caller: in the panel while it runs, its pages marked. Stop answers at once (exit 10) and cancels
  /// it, without waiting for what it's waiting on (a script `Runtime.terminateExecution` is ending, say).
  func markedRun(as caller: DewCaller, color: AgentColor?, _ body: @escaping @MainActor () async -> DewResponse) async -> DewResponse {
    let id = UUID()
    let reply = OneReply()
    let task = Task { @MainActor in
      let response = await DewCaller.$current.withValue(caller) { await body() }
      reply.send(response)
    }
    presence.began(caller.startKey, label: caller.label, color: color, id: id) {
      // A script it's running in a page now ends; nothing is sent to a page it isn't running one in.
      if let browser = caller.evaluating { Task { _ = try? await browser.devToolsMethod("Runtime.terminateExecution", params: [:]) } }
      task.cancel()
      let failure = Self.stoppedFailure(caller)
      reply.send(DewResponse(exitCode: failure.code, stderr: "dew \(caller.command): \(failure.message)"))
    }
    let response = await withTaskCancellationHandler {
      await withCheckedContinuation { reply.wait($0) }
    } onCancel: { task.cancel() }
    presence.finished(caller.startKey, id: id, pages: caller.touched, popups: caller.touchedPopups)
    return response
  }

  /// The agent run a caller is, for hub sessions' ownership: nil without agents.
  static func agentRun(_ caller: DewCaller) -> String? { AppExtras.commandLine?.agentRun(caller) }

  // MARK: Sessions

  /// The workspace of the caller's session (nil: none, the pages in front are its).
  var sessionWorkspace: Workspace? { agents?.sessionWorkspace(self) }
  /// The chat in Agents of the caller's hub session.
  var sessionThread: AgentThread? { agents?.sessionThread(self) }
  /// The pages of the caller's hub session's chat.
  func sessionThreadPages() -> [BrowserTab]? { agents?.sessionThreadPages(self) }
  var sessionThreadPlacement: ThreadPages? { agents?.sessionThreadPlacement(self) }
  func sessionPage(side: Bool) throws -> UUID? { try agents?.sessionPage(self, side: side) }
  func showInSession(_ tabID: UUID) { agents?.showInSession(self, tabID) }
  func isOwnSessionPage(_ tabID: UUID) -> Bool { agents?.isOwnSessionPage(self, tabID) ?? true }
  func ensureAutomaticSession() throws { try agents?.ensureAutomaticSession(self) }
  func noteSessionStep(_ text: String) { agents?.noteSessionStep(self, text) }

  /// A page the command acts on: noted as the command's (`DewCaller.touched`, whose permission questions its answer
  /// says), with the agent's marker.
  func touchPage(_ summary: TabSummary) throws {
    if let agents { return try agents.touchPage(self, summary) }
    if let caller = DewCaller.current { markTouched(summary, by: caller, color: nil) }
  }

  /// The page gets the caller's marker, the first time the command acts on it.
  func markTouched(_ summary: TabSummary, by caller: DewCaller, color: AgentColor?) {
    // A pop-up's marker is on its own card: the page under it isn't what the agent acts on.
    if let popup = summary.popup {
      if caller.touch(popup: popup.browser) {
        presence.touched(popup: popup.browser, opener: summary.id, by: caller.key, label: caller.label, color: color)
      }
      return
    }
    if caller.touch(summary.id) { presence.touched(summary.id, by: caller.key, label: caller.label, color: color) }
  }

  func refuseOtherThreadsPage(_ tabID: UUID) throws { try agents?.refuseOtherThreadsPage(self, tabID) }

  /// The page `summary` as the command meets it: the page itself, or for an agent's command that changes one of the
  /// person's pages, its copy in the agent's chat in Agents (`AgentPageCopy`).
  func ownCopy(of summary: TabSummary, at address: URL? = nil) throws -> TabSummary {
    try agents?.ownCopy(self, of: summary, at: address) ?? summary
  }

  // MARK: The person

  /// Waits while the person has taken over `page` (nil: they hadn't).
  func waitForPerson(_ page: TabSummary) async throws -> TimeInterval? { try await agentWaitForPerson(page) }
  func waitForPerson(at point: NSPoint, in window: NSWindow) async throws -> TimeInterval? {
    try await agentWaitForPerson(at: point, in: window)
  }
  func waitForPersonOnPageInFront() async throws -> TimeInterval? { try await agentWaitForPersonOnPageInFront() }

  /// `output`, saying how long it waited for the person.
  static func noting(waited: TimeInterval?, _ output: Output) -> Output { agentNoting(waited: waited, output) }

  func acting<T>(on page: TabSummary, _ browser: any BrowserHandle, _ body: () async throws -> T) async rethrows -> T {
    try await agentActing(on: page, browser, body)
  }

  /// Shows where the agent's input goes on the page (its pointer).
  func showTarget(_ kind: AgentCursorKind, at point: (x: Double, y: Double, label: String)? = nil, find: String? = nil,
                  focus: Bool = false, in browser: any BrowserHandle, page: TabSummary) async {
    await agentShowTarget(kind, at: point, find: find, focus: focus, in: browser, page: page)
  }

  // MARK: Questions to the person

  /// `dew dialog ask`: put to the person.
  func askAboutPrompt(_ asked: OpenQuestion, wants: String, _ args: DewArguments) async throws -> Output {
    try await agentAskAboutPrompt(asked, wants: wants, args)
  }

  /// `dew ui` input landing on a needs-you card at a window's top right is refused.
  func requireNoNeedsYouCard(at point: NSPoint?, in window: NSWindow) throws {
    try agentRequireNoNeedsYouCard(at: point, in: window)
  }
}
