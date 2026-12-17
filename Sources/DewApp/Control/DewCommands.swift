import AppKit
import DewCore
import DewEngine

/// JSON null for a missing value.
func orNull(_ value: Any?) -> Any { value ?? NSNull() }

/// What `dew` can do: one handler per command, run on the main actor against the active window's
/// `AppState` and the command system, through the same paths the app's own UI uses. Page commands
/// (`DewCommands+Page.swift`) work through the page's DevTools protocol, so none of them needs Dew in front; screenshots
/// and the app's own UI are in `DewCommands+Screen.swift`.
@MainActor
final class DewCommands {
  weak var delegate: AppDelegate?
  init(appDelegate: AppDelegate) {
    delegate = appDelegate
    trackMenus()
    installPresenceHooks()
    AppExtras.commandLine?.install(self)
  }


  /// A command's answer: what to print, and the same as data for `--json`.
  struct Output {
    var text: String
    var data: Any
    /// An answer that isn't a failure but has its own exit status (`dew ask-human`'s Can't).
    var code: Int32 = 0
    init(_ text: String, data: Any? = nil) { self.text = text; self.data = data ?? ["message": text] }
  }

  /// Input `dew ui` / `dew press` deliver, marked as agent input while it's handled (`AgentInput`): auto mode's switches
  /// refuse to turn on under it, and what they refused is added to the command's answer.
  func asAgentInput(_ body: () async throws -> Output) async throws -> Output {
    AgentInput.refused = nil
    WindowInput.forgetQueuedMouseUps()
    var refusedKeyboard: String?
    var output = try await AgentInput.during(outsideAgent: Self.fromAgent && !Self.isDewAgentCall) { () async throws -> Output in
      let output = try await body()
      // A posted mouse-up is handled on the run loop's next pass: still under the mark. A control acts on it, so the
      // answer waits for every one this command posted (up to a second), and a switch it pressed can say it refused.
      await WindowInput.settle(0.05)
      for _ in 0..<50 where WindowInput.ownMouseUpsQueued > 0 { await WindowInput.settle(0.02) }
      await WindowInput.settle(0.02)
      refusedKeyboard = AgentInput.command?.refusedKeyboard
      return output
    }
    // A popover or Quick Search it opened while Dew is behind: not opened, and the command fails (`PanelKeyboard`).
    if let refusal = refusedKeyboard {
      AgentInput.refused = nil
      throw Failure(refusal, code: PanelKeyboard.refusalExitCode, data: ["opened": false, "refused": "keyboard"])
    }
    if let refused = AgentInput.refused {
      AgentInput.refused = nil
      output.text += "\n" + refused
      if var data = output.data as? [String: Any] {
        data["refused"] = refused
        output.data = data
      }
    }
    return output
  }

  struct Failure: Error {
    var message: String
    var code: Int32 = 1
    /// What `--json` prints as well as the message (a `--settled` that ran out: what was done and what was still going on).
    var data: Any?
    init(_ message: String, code: Int32 = 1, data: Any? = nil) { self.message = message; self.code = code; self.data = data }
  }

  typealias Handler = @MainActor (DewCommands, DewArguments) async throws -> Output

  struct Command {
    var name: String
    var usage: String
    var summary: String
    var handler: Handler
  }

  // MARK: Entry

  /// The commands that run Dew's own actions, which can bring it forward (⌥⌘N's bar picks a mini-window): what they cause
  /// doesn't take the user's focus. Only these, which take a moment: nothing that waits on a page may hold it, or a link
  /// opened from another app wouldn't come forward for as long as a `dew wait` or a script runs.
  static let commandsThatKeepFocusAway: Set<String> = ["run", "press", "ui"]

  /// Sends the tool a line to print while the command runs (`DewStream`), for as long as its task runs: a task-local,
  /// since requests interleave across awaits on this one object. Nil for commands run in-process.
  @TaskLocal static var stream: (@Sendable (String) -> Void)?
  /// Who the command being handled runs for (`DewControlServer`, from the socket's peer). Nil only for commands run
  /// in-process.
  @TaskLocal static var caller: AgentIdentity?
  /// An agent's request, held to what's the person's (`refuseForAgent`, the readouts that leave the person's out): one
  /// through `dew mcp` (`forAgentTool`), or a shell's `dew` under a known agent's own process
  /// (`AgentIdentity.isAgentsOwnProcess`). What only `dew mcp` changes (its sessions, files and `-o`) stays on
  /// `forAgentTool`. The person's own terminal, or an editor's terminal they type in, isn't one.
  static var fromAgent: Bool { forAgentTool || caller?.isAgentsOwnProcess == true }
  /// Dew Agent's own step, which keeps its own rules (`DewAgentPolicy`) and its files answer.
  static var isDewAgentCall: Bool { caller.map(AgentPermissions.isDewAgent) ?? false }
  /// An outside agent's call through `dew mcp`: what only `dew mcp` refuses, such as other apps' links (`OtherAppLinks`).
  static var outsideAgentTool: Bool { forAgentTool && !isDewAgentCall }
  /// Sends the tool a line to print to stderr while the command waits (`DewNotice`).
  @TaskLocal static var notice: (@Sendable (String) -> Void)?
  /// Set round Dew Agent's `ask-human` while its chat is closed: the question is a notice on the page that opens the chat
  /// (`AgentPresence.Question.opensChat`), not the card with Done and Skip. Never from the socket.
  @TaskLocal static var opensChat: (@MainActor @Sendable (AppState?) -> Void)?
  /// Set round a Dew Agent thread's commands: `open` without a workspace opens in its folder in Agents
  /// wherever the chat was started. Never from the socket.
  @TaskLocal static var threadPages: ThreadPages?

  /// Where a Dew Agent thread's new pages go (`threadPages`): the hub, then into the thread's folder (`place`, right after
  /// the page is made, before its browser is: it starts in the thread's sign-ins). `refusal`: why none may open (the
  /// sign-ins it browses with are gone).
  /// `--workspace Agents`: the hub's pages are its threads'.
  static let agentsNotAWorkspace = Failure("Agents holds agents' threads, not pages of its own: open without --workspace, in your session "
                                           + "(dew session start makes one), and the page goes in its thread's folder there", code: 2)
  /// `dew workspaces go Agents` from a hub session: the hub as it was, not its page (`dew go` takes the person to that).
  static let sessionShowsItsPageWithGo = Failure("a session doesn't take the person to Agents: to show them one of your pages they asked "
                                                  + "to see, dew go <page>; when a page needs them to do something, dew ask-human", code: 2)

  struct ThreadPages: Sendable {
    var workspace: UUID
    var refusal: String?
    /// A job's worker's thread: every page it names, lists or gets by default
    /// is one of its own folder's (`ownThreadPages`), never the person's or another thread's.
    var ownThread: UUID? = nil
    /// A Dew Agent chat's `navigate`, `back` or `forward`: only on a page of this thread's
    /// folder, after any wait as before it (`refuseOtherThreadsPage`).
    var navigatesOnlyIn: UUID? = nil
    /// A Dew Agent chat's own thread in Agents: Task Manager's list (`dew tasks`) names its folder's pages there, never
    /// another thread's.
    var chatThread: UUID? = nil
    var place: @MainActor @Sendable (UUID) -> Void
  }

  /// A job's worker's own pages (`ThreadPages.ownThread`): its folder's web pages in Agents, never its chat. Nil for
  /// every other caller.
  func ownThreadPages() -> [BrowserTab]? {
    guard let id = Self.threadPages?.ownThread, let app = delegate?.appState else { return nil }
    guard let hub = app.library.workspace(withID: Workspace.agentsWorkspaceId) else { return [] }
    return app.actions.agentThreadPages(id, in: hub).filter { $0.dewPage != .agentThread && !$0.liveState.pendingDeletion }
  }

  func handle(_ request: DewRequest, caller: AgentIdentity, stream: @escaping @Sendable (String) -> Void,
              notice: @escaping @Sendable (String) -> Void) async -> DewResponse {
    let caller = AppExtras.commandLine?.identity(for: caller) ?? caller
    return await Self.$caller.withValue(caller) {
      await Self.$pageSites.withValue(PageSites()) {
      await Self.$stream.withValue(stream) {
        await Self.$notice.withValue(notice) {
          if let refused = await admitWhileOff(request, caller: caller, notice: notice) { return refused }
          // Which agent used Dew today (docs/analytics.md): its name from Dew's own list, or "app" / "unknown". Not Dew Agent.
          if caller.key != AgentIdentity.dewAgentKey { Analytics.capture(.agentActiveDay(agent: caller.analyticsName)) }
          return await handle(request)
        }
      }
      }
    }
  }

  /// The shell the request came from: task-locals, since requests interleave across awaits on this one object (a
  /// relative `-o` read after a permission wait mustn't take another request's folder).
  struct Shell: Sendable {
    var cwd: URL
    var environment: [String: String]
  }
  @TaskLocal static var shell: Shell?

  func handle(_ request: DewRequest) async -> DewResponse {
    // A dew command (`dew open --background`, never through `sendEvent:`): the message pump keeps its 33 ms bound. Not
    // for one that only reads Dew's state (`dew status`): polling it mustn't keep an idle Dew busy.
    if Self.marksPumpActivity(request.argv) { notePumpActivity() }
    let shell = Shell(cwd: URL(fileURLWithPath: request.cwd, isDirectory: true), environment: request.environment ?? [:])
    return await Self.$shell.withValue(shell) { await handleInShell(request) }
  }

  private func handleInShell(_ request: DewRequest) async -> DewResponse {
    if request.client == DewRequest.agentToolClient, !Self.forAgentTool {
      return await Self.$forAgentTool.withValue(true) { await handle(request) }
    }
    var argv = request.argv
    guard !argv.isEmpty else { return DewResponse(stdout: helpText()) }
    let name = argv.removeFirst().lowercased()
    // A `dew mcp` started before `dew catalog` had its name still asks by the old one, and reads exit 2 as an older
    // Dew. Not an alias: it says what's true, which that `dew mcp` shows as it is.
    // lint: spelling-ok the command's old name, as a `dew mcp` started before the update sends it
    if name == "catalogue" {
      return DewResponse(exitCode: 1, stderr: "dew mcp is older than this Dew: restart it (restart your AI app)")
    }
    guard let command = Self.commands.first(where: { $0.name == name }) ?? Self.aliases[name].flatMap({ alias in
      Self.commands.first { $0.name == alias }
    }) else {
      return DewResponse(exitCode: 2, stderr: "dew: no command \"\(name)\" (dew help lists them)")
    }
    let keepsFocusAway = Self.commandsThatKeepFocusAway.contains(command.name)
    if keepsFocusAway { AppActivation.dewCommandsRunning += 1 }
    defer { if keepsFocusAway { AppActivation.dewCommandsRunning -= 1 } }
    // A page's request to open another app meanwhile is put to the person (`OtherAppLinks`).
    let holdsOtherApps = Self.outsideAgentTool
    if holdsOtherApps { OtherAppLinks.begin() }
    defer { if holdsOtherApps { OtherAppLinks.end() } }
    let args: DewArguments
    let caller: DewCaller
    do {
      args = try DewArguments(parsing: argv)
      if args.has("help") || args.has("h") {
        return DewResponse(stdout: "usage: dew \(command.usage)\n\n\(command.summary)")
      }
      if Self.fromAgent { try refuseForAgent(command.name, args) }
      // Who it's from: its session, and whether the person stopped it.
      caller = try AppExtras.commandLine?.caller(self, for: request, args: args, command: command.name)
        ?? DewCaller(command: command.name, identity: Self.caller)
      caller.actsOnPage = AgentPageCopy.acts(command.name, args)
      caller.inPlace = args.has(AgentPageCopy.inPlaceOption)
      if let agents = AppExtras.commandLine {
        try agents.admit(self, caller, args: args)
      } else {
        try checkNotStopped(caller)
        try checkNoOpenQuestion(caller, args: args)
      }
    } catch {
      return response(to: error, name: name, usage: command.usage, json: request.json)
    }
    return await run(as: caller) { [self] in
      // A command that acted on a copy of the person's page says so (`ownCopy`).
      notingCopy(await perform(command, name: name, args: args, request: request), caller, command: name)
    }
  }

  private func perform(_ command: Command, name: String, args: DewArguments, request: DewRequest) async -> DewResponse {
    do {
      if command.name == "batch" { return await batch(request, args) }
      // Checked before the command runs: a bad --max-chars mustn't come after a click has gone.
      let window = try ownBudget(command.name, args) ? nil : DewOutputWindow(args)
      var output = notingPrompts(try await command.handler(self, args), command: command.name)
      // Acted on a copy of the person's page: which, as data too (`ownCopy`), so an agent keeps the copy's id.
      if let copied = DewCaller.current.flatMap(copyData), var data = output.data as? [String: Any] {
        data["copied"] = copied
        output.data = data
      }
      if let window, !Self.commandsThatCutTheirOwnText.contains(command.name) {
        return try windowed(output, window, json: request.json, command: name)
      }
      return DewResponse(exitCode: output.code, stdout: request.json ? Self.json(output.data) : output.text)
    } catch {
      return response(to: error, name: name, usage: command.usage, json: request.json)
    }
  }

  func response(to error: any Error, name: String, usage: String, json: Bool) -> DewResponse {
    switch error {
    case let problem as DewOutputWindow.Problem:
      return DewResponse(exitCode: problem.isUsage ? 2 : 1, stderr: "dew \(name): \(problem)")
    case let failure as Failure:
      return DewResponse(exitCode: failure.code, stdout: json ? failure.data.map(Self.json) ?? "" : "", stderr: "dew \(name): \(failure.message)")
    case let error as DewArguments.ParseError:
      return DewResponse(exitCode: 2, stderr: "dew \(name): \(error)\nusage: dew \(usage)")
    default:
      return DewResponse(exitCode: 1, stderr: "dew \(name): \(error)")
    }
  }

  /// Pages kept awake for input, and what will let them sleep (`wake`).
  /// By page id, or a pop-up's ref (`TabSummary.Popup.ref`).
  var awakePages: [String: Task<Void, Never>] = [:]

  /// The refs given so far, in every page (`DewRefBook`): one count for the app, so a ref from one page is stale in any
  /// other. And each page's last `dew snapshot` for `--diff`, by the page's id.
  var refBook = DewRefBook()
  /// The page call giving out refs now (`givingRefs`), which the next waits for.
  var refsBeingGiven: Task<Void, Never>?
  /// Each page's last snapshot, per agent and run (`--diff`'s baseline: what that agent saw, not another's later look).
  var lastSnapshots: [String: DewSnapshot] = [:]
  /// Per agent and per run (each Dew Agent chat is a run of its own, `AgentIdentity.dewAgent(chat:)`): one chat's look doesn't
  /// move another's baseline.
  static func snapshotKey(_ page: UUID) -> String { page.uuidString + "|" + (caller?.key ?? "") + "|" + (caller?.run ?? "") }
  /// A pop-up's (`--tab popup-<id>`) apart from its opener's, still starting with the opener's id (closed pages' go).
  static func snapshotKey(_ page: TabSummary) -> String {
    snapshotKey(page.id) + (page.popup.map { "|" + $0.ref } ?? "")
  }
  /// Pages whose engine didn't answer for their frames in time: until when `snapshot` doesn't ask it again, for which
  /// document (a navigation asks again).
  var engineFramesQuietUntil: [UUID: (until: Date, document: String)] = [:]

  /// Pages `dew console` / `dew network` watch (`PageLogs`).
  var pageLogs: [UUID: PageLogs] = [:]

  /// Menus being shown, outermost first (a context menu, a page's `<select>`): `dew ui state`. The menu bar's own
  /// tracking is left out.
  var openMenus: [NSMenu] = []
  private var menuObservers: [NSObjectProtocol] = []

  private func trackMenus() {
    let center = NotificationCenter.default
    menuObservers = [
      center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] note in
        nonisolated(unsafe) let menu = note.object as? NSMenu
        MainActor.assumeIsolated {
          guard let self, let menu, menu !== NSApp.mainMenu, !self.openMenus.contains(where: { $0 === menu }) else { return }
          self.openMenus.append(menu)
        }
      },
      center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] note in
        nonisolated(unsafe) let menu = note.object as? NSMenu
        MainActor.assumeIsolated { self?.openMenus.removeAll { $0 === menu } }
      },
    ]
  }

  /// Pages drawing their popups while `dew` acts on them (`holdPopupsInPage`).
  var popupHolds: [UUID: PopupHold] = [:]
  final class PopupHold {
    var users = 0
    var release: Task<Void, Never>?
    weak var browser: (any BrowserHandle)?
  }

  /// Page input runs going on, and the native list menus closed meanwhile (`guardNativeLists`).
  var nativeListGuards: [InputProgress] = []
  var nativeListObserver: (any NSObjectProtocol)?
  var personInputMonitor: Any?
  /// The person's last press or release seen while the watch is on (event time, seconds since boot).
  var personInputAt: TimeInterval?

  /// Pages whose tools (`dew tools`) are being listed or called.
  var pageToolsBusy: Set<UUID> = []

  /// The shell's working directory, for relative paths.
  var cwd: URL { Self.shell?.cwd ?? URL(fileURLWithPath: NSHomeDirectory()) }
  /// The shell's `DewRequest.connectVariables`, for `connect`.
  var environment: [String: String] { Self.shell?.environment ?? [:] }

  func path(_ argument: String) -> URL {
    let expanded = (argument as NSString).expandingTildeInPath
    return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : cwd.appendingPathComponent(expanded)
  }

  /// Commands that fit their output to `--max-chars` themselves, a whole line at a time and what matters most first
  /// (`snapshot`: what's on screen, then controls before text), so `DewOutputWindow` doesn't cut them mid-line.
  static let commandsWithOwnBudget: Set<String> = ["snapshot"]

  /// The commands that apply `--max-chars` / `--offset` themselves, to their page text only, so the header that says
  /// where it came from and that it's untrusted, and the note on what's left, are on every part (DewCommands+PageText.swift).
  static let commandsThatCutTheirOwnText: Set<String> = ["text", "html"]

  /// Whether `command` keeps its own `--max-chars`; such a command has no parts to read on, so `--offset` is refused.
  func ownBudget(_ command: String, _ args: DewArguments) throws -> Bool {
    guard Self.commandsWithOwnBudget.contains(command) else { return false }
    if args[option: DewOutputWindow.offsetOption] != nil {
      throw Failure("no --offset: \(command) fits what matters most into --max-chars (--diff gives only what changed)", code: 2)
    }
    return true
  }

  /// `--max-chars` / `--offset` (`DewOutputWindow`), for every command. Text: that part of what it prints, and a note on
  /// stderr when there's more. JSON: the part, where it is, and what's left, as data; a command's data that isn't text
  /// is cut from its JSON (compact), so the parts joined are that JSON.
  func windowed(_ output: Output, _ window: DewOutputWindow, json: Bool, command: String) throws -> DewResponse {
    guard json else {
      let cut = try window.cut(output.text)
      return DewResponse(exitCode: output.code, stdout: cut.content, stderr: cut.note.map { "dew \(command): \($0)" } ?? "")
    }
    let text = output.data as? String
    let cut = try window.cut(text ?? Self.compactJSON(output.data))
    return DewResponse(exitCode: output.code, stdout: Self.json([
      "content": cut.content, "format": text == nil ? "json" : "text", "offset": cut.offset, "total": cut.total, "more": cut.more,
      "nextOffset": orNull(cut.nextOffset),
    ] as [String: Any]))
  }

  /// One line of JSON (`dew batch --json`'s lines, and data cut by `--max-chars`).
  static func compactJSON(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber || value is NSNull,
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }

  static func json(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber,
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    else { return "null" }
    return String(decoding: data, as: UTF8.self)
  }

  // MARK: The app

  var app: AppState {
    get throws {
      guard let app = delegate?.appState else { throw Failure("Dew has no window yet") }
      return app
    }
  }

  var env: CommandEnvironment {
    get throws {
      guard let env = delegate?.commandSystem?.env else { throw Failure("Dew is still starting") }
      return env
    }
  }

  /// Browser commands wait for the account (`CommandSystem.allowsBrowserCommands`): say so instead of doing nothing.
  func requireBrowser() throws {
    let app = try app
    if app.requiresSignIn { throw Failure("Dew is signed out: sign in in the app first", code: 5) }
    if app.onboarding != nil { throw Failure("Dew is still showing its setup: finish it in the app first", code: 5) }
  }

  // MARK: Tables

  /// Rows of columns, padded; the last column isn't.
  static func table(_ rows: [[String]]) -> String {
    guard let width = rows.map(\.count).max(), width > 0 else { return "" }
    var widths = [Int](repeating: 0, count: width)
    for row in rows { for (i, cell) in row.enumerated() where i < width - 1 { widths[i] = max(widths[i], cell.count) } }
    return rows.map { row in
      // Padded by characters (`padding(toLength:)` counts UTF-16 and cuts emoji short).
      row.enumerated().map { i, cell in i < row.count - 1 ? cell + String(repeating: " ", count: max(0, widths[i] - cell.count)) : cell }
        .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
    }.joined(separator: "\n")
  }

  static func shortID(_ id: UUID) -> String { String(id.uuidString.prefix(8)).lowercased() }

  static func clip(_ text: String, _ limit: Int = 60) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: " ")
    return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
  }

  // MARK: Workspaces and pages

  /// Sidebar workspaces (hidden special ones left out), numbered from 1 as `dew workspaces` shows them.
  func listedWorkspaces() throws -> [WorkspaceSummary] {
    try app.sidebarWorkspaces
  }

  /// A workspace by number, title, or id (at least its first 4 characters): `DewReference` says what each means. Part of
  /// a title will do only with `partialTitles`.
  func workspace(_ ref: String?, partialTitles: Bool = true) throws -> WorkspaceSummary {
    let app = try app
    if ref == nil, let ws = sessionWorkspace, let own = app.workspaces.first(where: { $0.id == ws.id }) { return own }
    guard let ref, ref != "current" else {
      guard let id = app.currentWorkspaceID, let current = app.workspaces.first(where: { $0.id == id }) else { throw Failure("no workspace is open") }
      return current
    }
    let listed = try listedWorkspaces()
    let everything = app.workspaces + app.archivedWorkspaces
    switch DewReference.find(ref, numbered: listed.map(\.id), among: everything.map { .init(id: $0.id, title: $0.title) }, partialTitles: partialTitles) {
    case .found(let id):
      guard let match = everything.first(where: { $0.id == id }) else { throw Failure("that workspace is gone") }
      return match
    case .empty: throw Failure("the workspace's name is empty (dew workspaces lists them)", code: 2)
    case .none:
      throw Failure(Int(ref) != nil ? "no workspace \(ref): dew workspaces lists \(listed.count)" : "no workspace \"\(ref)\" (dew workspaces lists them)")
    case .ambiguous(let count): throw Failure("\"\(ref)\" matches \(count) workspaces; use its number or id")
    }
  }

  /// The current workspace's pages in sidebar order, numbered from 1 as `dew tabs` shows them.
  func listedTabs(in workspaceID: UUID?) throws -> [TabSummary] {
    let app = try app
    // A job's worker's are its folder's, whatever workspace is in front.
    if let own = ownThreadPages() { return own.compactMap { app.tab($0.id) } }
    // A hub session's pages are its thread's own.
    if workspaceID == nil || workspaceID == Workspace.agentsWorkspaceId, let own = sessionThreadPages() {
      return own.compactMap { app.tab($0.id) }
    }
    // An outside agent without a hub session lists none of Agents: its pages are its threads'.
    if (workspaceID ?? sessionWorkspace?.id ?? app.currentWorkspaceID) == Workspace.agentsWorkspaceId, let caller = DewCaller.current,
       Self.agentRun(caller) != nil || Self.forAgentTool, !caller.isDewAgent, Self.threadPages == nil { return [] }
    guard let workspaceID = workspaceID ?? sessionWorkspace?.id ?? app.currentWorkspaceID else { return [] }
    return app.pages(inWorkspace: workspaceID)
  }

  /// A page: "active" (default), "main", "side", a number from `dew tabs`, or an id (at least its first 4 characters).
  /// In an agent session, "active", "main", "side" and numbers are the session's pages. An agent's command that changes
  /// one of the person's pages gets its copy in the agent's chat in Agents instead (`ownCopy`; `at`: the address it
  /// loads there, `navigate --tab`). The page gets the agent marker (`touchPage`).
  /// `popup-<id>` names a pop-up or Peek over a page (`dew tabs` lists them under it): only for a command that says it
  /// works in one (`popups`), which then reaches its browser (`browser(_:)`); it's the opener's otherwise for its thread,
  /// session and the person taking over.
  func tab(_ ref: String?, at address: URL? = nil, popups: Bool = false) throws -> TabSummary {
    let page = try resolvePage(ref, popups: popups)
    // A private page is the person's alone (`refusePrivatePage`).
    try refusePrivatePage(page)
    let summary = try ownCopy(of: page, at: address)
    try touchPage(summary)
    return summary
  }

  /// `resolveTab`, and `popup-<id>` refs.
  private func resolvePage(_ ref: String?, popups: Bool) throws -> TabSummary {
    guard let ref, let id = TabSummary.Popup.browser(inRef: ref) else { return try resolveTab(ref) }
    let app = try app
    guard let popup = app.runtime.agentPopup(id) else {
      // Kept as a page (Keep as page, Pop out, Send to side): the same browser is a page's now, and its ref goes there.
      if let tab = app.runtime.tab(forBrowser: id) {
        let page = try resolveTab(tab.id.uuidString)
        Self.notice?("\(ref) is a page now (\(Self.shortID(page.id))): it was kept as a page")
        return page
      }
      let opener = PopupOpeners.shared.opener(of: id).flatMap { app.tab($0) }
      throw Failure("\(ref) is closed" + (opener.map { "; its page is \(Self.shortID($0.id))" } ?? "") + " (dew tabs lists the pages and their pop-ups)")
    }
    // The opener as this caller may name it: a session's, a thread's or a worker's own page, never another's.
    let opener = try resolveTab(popup.opener.id.uuidString)
    // Only once it's this caller's to name: a closed one's answer names its page.
    PopupOpeners.shared.note(id, opener: popup.opener.id)
    let named = "\(ref) is a \(popup.isPeek ? "Peek" : "pop-up") over page \(Self.shortID(opener.id))"
    guard popups else {
      throw Failure("\(named), not a page of the sidebar: this command works on pages (snapshot, text, click, type and the other page "
                    + "commands work in it)", code: 2)
    }
    if HiddenFromAgents.hides(popup.handle.state.url) {
      throw Failure(HiddenFromAgents.refusal("dew can't read or act in that \(popup.isPeek ? "Peek" : "pop-up")"), code: HiddenFromAgents.code)
    }
    var page = opener
    page.popup = TabSummary.Popup(browser: popup.id, isPeek: popup.isPeek, openerURL: opener.url, openerTitle: opener.title,
                                  via: popup.openedVia.map(\.id))
    page.url = popup.handle.state.url
    page.title = popup.handle.state.title
    page.overriddenTitle = nil
    page.isFreshNewPage = false
    return page
  }

  /// Each pop-up's opener as `dew` last named it: a pop-up that closed is answered with its page.
  @MainActor final class PopupOpeners {
    static let shared = PopupOpeners()
    private var openers: [BrowserID: UUID] = [:]
    func note(_ popup: BrowserID, opener: UUID) {
      if openers.count > 200 { openers = [:] }
      openers[popup] = opener
    }
    func opener(of popup: BrowserID) -> UUID? { openers[popup] }
  }

  private func resolveTab(_ ref: String?) throws -> TabSummary {
    let app = try app
    let ref = ref ?? "active"
    if let own = ownThreadPages() { return try resolveOwn(ref, in: own, app: app) }
    let id: UUID?
    let inSession = sessionWorkspace != nil
    switch ref.lowercased() {
    case "active", "current", "focused": id = inSession ? try sessionPage(side: false) : app.activeTabID ?? app.primaryTabID
    case "main", "primary": id = inSession ? try sessionPage(side: false) : app.primaryTabID
    case "side", "secondary": id = inSession ? try sessionPage(side: true) : app.secondaryTabID
    default:
      let tabs = try listedTabs(in: nil)
      switch DewReference.find(ref, numbered: tabs.map(\.id), among: app.tabs.map { .init(id: $0.id) }) {
      case .found(let match): id = match
      case .empty: throw Failure("the page's name is empty (dew tabs lists them)", code: 2)
      case .none:
        throw Failure(Int(ref) != nil ? "no page \(ref) in this workspace (it has \(tabs.count))" : "no page \"\(ref)\" (dew tabs lists them)")
      case .ambiguous(let count): throw Failure("\"\(ref)\" matches \(count) pages; give more of its id")
      }
    }
    guard let id, let summary = app.tab(id) else {
      throw Failure(ref == "active" ? "no page is open (dew open <url> opens one)" : "no \(ref) page")
    }
    return summary
  }

  /// A job's worker's page (`ownThreadPages`): "active" and "main" are its newest, a number is from its own list, an id
  /// matches only its own pages; it has no side page.
  private func resolveOwn(_ ref: String, in own: [BrowserTab], app: AppState) throws -> TabSummary {
    let id: UUID?
    switch ref.lowercased() {
    case "active", "current", "focused", "main", "primary": id = own.max { $0.createdAt < $1.createdAt }?.id
    case "side", "secondary": id = nil
    default:
      switch DewReference.find(ref, numbered: own.map(\.id), among: own.map { .init(id: $0.id) }) {
      case .found(let match): id = match
      case .empty: throw Failure("the page's name is empty (dew tabs lists them)", code: 2)
      case .none: throw Failure("no page \"\(ref)\" of yours (dew tabs lists them): open one of your own with open")
      case .ambiguous(let count): throw Failure("\"\(ref)\" matches \(count) pages; give more of its id")
      }
    }
    guard let id, let summary = app.tab(id) else { throw Failure("you have no page yet: open one of your own with open") }
    return summary
  }

  func browserTab(_ summary: TabSummary) throws -> BrowserTab {
    guard let tab = try app.library.tab(withID: summary.id) else { throw Failure("that page is gone") }
    return tab
  }

  /// The page's browser, loading it first when it isn't (a page that never loaded, or one unloaded to save memory).
  /// Refused while the page shows Dew's error card or a certificate warning (`refuseUnderErrorCard`): what's under it
  /// isn't for an agent. `underErrorCard`: a caller that only reads the browser's history or state.
  func browser(_ summary: TabSummary, underErrorCard: Bool = false) async throws -> any BrowserHandle {
    let app = try app
    let tab = try browserTab(summary)
    try requireNotHidden(tab)
    if let popup = summary.popup {
      // A pop-up's own browser: it's always loaded while it shows.
      guard let handle = app.runtime.agentPopup(popup.browser)?.handle else { throw Failure("\(popup.ref) is closed; its page is \(Self.shortID(summary.id))") }
      // Where it is now (a site question may have waited): never one of Dew's hidden pages.
      if HiddenFromAgents.hides(handle.state.url) {
        throw Failure(HiddenFromAgents.refusal("dew can't read or act in that \(popup.kind)"), code: HiddenFromAgents.code)
      }
      if !underErrorCard { try refuseUnderErrorCard(handle) }
      return handle
    }
    let wasLoaded = app.runtime.browser(for: tab) != nil && !tab.liveState.isDiscarded
    if !wasLoaded {
      _ = try await waitForLoad(summary, timeout: 30)
      // Still the caller's after the wait: the person may have moved it to another thread, or out of a worker's folder.
      try refuseOtherThreadsPage(summary.id)
    }
    guard let browser = app.runtime.ensureBrowser(for: tab, startsHidden: true) else { throw noWebsite(summary) }
    if !underErrorCard { try refuseUnderErrorCard(browser) }
    return browser
  }

  /// A page `dew` can't read or act in (`HiddenFromAgents`): Dew's agents pages, and a page that's Dew's for a moment.
  func requireNotHidden(_ tab: BrowserTab, _ what: String = "dew can't read or act in that page") throws {
    if HiddenFromAgents.hides(tab) { throw Failure(HiddenFromAgents.refusal(what, tab: tab), code: HiddenFromAgents.code) }
  }

  func noWebsite(_ summary: TabSummary) -> Failure {
    Failure(summary.isFreshNewPage ? "that's a New Page: it has no website yet (dew navigate <url>)" : "that page has no website loaded")
  }

  func tabRow(_ t: TabSummary, number: Int?, app: AppState) -> (row: [String], data: [String: Any]) {
    var flags: [String] = []
    if t.id == app.primaryTabID { flags.append("main") }
    if t.id == app.secondaryTabID { flags.append("side") } else if t.isInSideView { flags.append("in-side") }
    if t.isPinned { flags.append("pinned") }
    if t.isPlayingAudio { flags.append(t.isAudioMuted ? "muted" : "audio") }
    if t.isPoppedOut { flags.append("mini-window") }
    if t.keepLoaded { flags.append("keep-loaded") }
    let tab = app.library.tab(withID: t.id)
    let loading: Bool
    if case .loading = tab?.liveState.loadState { loading = true } else { loading = false }
    if loading { flags.append("loading") }
    let loaded = tab.map { app.runtime.browser(for: $0) != nil && !$0.liveState.isDiscarded } ?? false
    if !loaded { flags.append("unloaded") }
    let depth = Self.depth(of: t, in: app)
    let name = t.isFreshNewPage ? "New Page" : t.overriddenTitle ?? t.title
    let title = String(repeating: "  ", count: depth) + Self.clip(name, 48)
    var data: [String: Any] = [
      "id": t.id.uuidString, "title": t.overriddenTitle ?? t.title, "url": orNull(t.url?.absoluteString), "flags": flags,
      "workspace": orNull(t.workspaceID?.uuidString), "parent": orNull(t.parentID?.uuidString), "loaded": loaded,
      "loading": loading,
      // The folder it shows in (a subpage: its parent's), by id as its row's `folderRow.<id>`.
      "folder": orNull(tab.flatMap { FolderLayout.folder(of: $0) }?.id.uuidString),
      // "Keep loaded": Dew's automatic passes don't free it (read only here; the person sets it in Dew).
      "keepLoaded": t.keepLoaded,
    ]
    if let number { data["number"] = number }
    return ([number.map(String.init) ?? "", Self.shortID(t.id), title, t.isFreshNewPage ? "" : Self.clip(t.url?.absoluteString ?? "", 50),
             flags.joined(separator: ",")], data)
  }

  static func depth(of tab: TabSummary, in app: AppState) -> Int {
    var depth = 0
    var parent = tab.parentID
    while let id = parent, depth < 20, let summary = app.tab(id) { depth += 1; parent = summary.parentID }
    return depth
  }

  /// Where a page was before a navigation was asked for, so a wait can tell the new page from the old one. (Not the
  /// target URL: redirects mean a page rarely ends up exactly there.)
  struct NavigationMark {
    var url: URL?
    var at = Date()
  }

  /// An agent's step (`dew`'s, Dew Agent's) is about to navigate or reload this page: its "Leave site?" for it doesn't
  /// ask (`AgentNavigations`).
  func agentNavigates(_ summary: TabSummary) {
    if let handle = liveBrowser(summary) { AgentNavigations.mark(handle) }
  }

  func navigationMark(_ summary: TabSummary) throws -> NavigationMark {
    if summary.popup != nil { return NavigationMark(url: liveBrowser(summary)?.state.url) }
    return NavigationMark(url: try app.runtime.browser(for: browserTab(summary))?.state.url)
  }

  /// Waits until the page is done loading (or `timeout`), loading it first if it isn't. With `mark`, until the navigation
  /// after it is done. One that doesn't begin within 3 s (a same-page link, a download, no response) leaves the page as it
  /// is, and the wait ends there.
  func waitForLoad(_ summary: TabSummary, timeout: TimeInterval, since mark: NavigationMark? = nil) async throws -> TabSummary {
    if let popup = summary.popup { return try await waitForPopupLoad(summary, popup, timeout: timeout, since: mark) }
    let app = try app
    let tab = try browserTab(summary)
    try requireNotHidden(tab)
    let wasLoaded = app.runtime.browser(for: tab) != nil && !tab.liveState.isDiscarded
    guard let first = app.runtime.ensureBrowser(for: tab, startsHidden: true) else { throw noWebsite(summary) }
    let mark = mark ?? (wasLoaded ? nil : NavigationMark(url: first.state.url))
    // Nothing to compare with (`dew wait` after a click): give what the click started the moment it takes to begin.
    if mark == nil { try? await Task.sleep(for: .milliseconds(150)) }
    var began = mark == nil
    let started = Date()
    while Date().timeIntervalSince(started) < timeout {
      // The tool left (`DewControlServer`). The sleep below wouldn't wait then, and this would hold the main thread.
      try Task.checkCancellation()
      let state = (app.runtime.browser(for: tab) ?? first).state
      if let mark, !began {
        let contentCame = tab.liveState.mainContentLoadedAt.map { $0 > mark.at } ?? false
        began = state.isLoading || state.url != mark.url || contentCame
      }
      if began, !state.isLoading, state.url != nil { return app.tab(summary.id) ?? summary }
      if !began, Date().timeIntervalSince(started) > 3 { return app.tab(summary.id) ?? summary }
      try? await Task.sleep(for: .milliseconds(100))
    }
    // A limit under those 3 s: nothing began, so nothing is loading.
    if !began { return app.tab(summary.id) ?? summary }
    throw Failure("the page was still loading after \(timeout.formatted()) s", code: 6)
  }

  /// `waitForLoad` for a pop-up or Peek (`--tab popup-<id>`): its own browser, always loaded while it shows. One that
  /// closes meanwhile (a sign-in done) ends the wait with its page.
  private func waitForPopupLoad(_ summary: TabSummary, _ popup: TabSummary.Popup, timeout: TimeInterval,
                                since mark: NavigationMark?) async throws -> TabSummary {
    let app = try app
    let refreshed = { [self] () throws -> TabSummary in
      guard app.runtime.agentPopup(popup.browser) != nil else { return summary.opener }
      return try tab(popup.ref, popups: true)
    }
    if mark == nil { try? await Task.sleep(for: .milliseconds(150)) }
    var began = mark == nil
    let started = Date()
    while Date().timeIntervalSince(started) < timeout {
      try Task.checkCancellation()
      guard let state = app.runtime.agentPopup(popup.browser)?.handle.state else { return summary.opener }
      if let mark, !began { began = state.isLoading || state.url != mark.url }
      if began, !state.isLoading, state.url != nil { return try refreshed() }
      if !began, Date().timeIntervalSince(started) > 3 { return try refreshed() }
      try? await Task.sleep(for: .milliseconds(100))
    }
    if !began { return try refreshed() }
    throw Failure("the \(popup.kind) was still loading after \(timeout.formatted()) s", code: 6)
  }

  /// Page input's `--wait`: asked for before the input is sent, so a bad `--timeout` stops it and the wait knows the page
  /// it started on. What it returns waits for the navigation that input began. One that begins more than 3 s later isn't
  /// seen, and input that starts none takes the 3 s.
  func inputWait(_ args: DewArguments, _ summary: TabSummary) throws -> @MainActor () async throws -> Void {
    guard args.has("wait") else { return {} }
    let limit = try timeout(args)
    let mark = try navigationMark(summary)
    return { [self] in _ = try await waitForLoad(summary, timeout: limit, since: mark) }
  }

  func timeout(_ args: DewArguments, default value: TimeInterval = 30) throws -> TimeInterval {
    guard let text = args[option: "timeout"] else { return value }
    guard let seconds = DewArguments.number(text), seconds > 0, seconds <= 86_400 else {
      throw Failure("--timeout needs a number of seconds, up to a day", code: 2)
    }
    return seconds
  }

  func url(from text: String) throws -> URL {
    let engine = try env.settings.settings.preferredSearchEngine
    guard let url = SearchNavigation.url(for: text, engine: engine, forceSearch: false) else { throw Failure("can't make a URL of \"\(text)\"") }
    if Self.outsideAgentTool, let refusal = OutsideAgentAccess.otherAppRefusal(url) { throw Failure(refusal) }
    if Self.fromAgent, !Self.isDewAgentCall, OutsideAgentAccess.isExtensionsPage(url) { throw Failure(OutsideAgentAccess.extensionsPagesRefusal) }
    return url
  }

  // MARK: Help

  func helpText() -> String {
    let rows = Self.commands.map { ["  " + $0.usage, $0.summary] }
    return """
      usage: dew [--json] <command> [arguments]       (dew <command> --help for one command)

      Pages are "active" (default), "main", "side", a number from `dew tabs`, or an id (its first 4 characters will do).
      A pop-up or Peek over a page is popup-<id> (`dew tabs` lists them under their page), for the page commands.
      Workspaces are a number from `dew workspaces`, a title, or an id. Every command takes --max-chars n and --offset n
      for part of its output.
      \(AppExtras.commandLine?.helpLine.map { $0 + "\n" } ?? "")
      \(Self.table(rows))
      """
  }
}

// MARK: - The commands

extension DewCommands {
  static let aliases: [String: String] = [
    "ls": "tabs", "pages": "tabs", "page": "tab", "goto": "navigate", "nav": "navigate", "eval": "js", "shot": "screenshot",
    "screen": "screenshot", "setting": "settings", "shortcut": "shortcuts", "ws": "workspaces", "workspace": "workspaces",
    "dialogs": "dialog", "--help": "help", "-h": "help", "logs": "console", "requests": "network", "ask": "ask-human",
  ].merging(AppExtras.commandLine?.aliases ?? [:]) { $1 }

  /// Every command: these, and in Dew's own build those for agents in Dew (`CommandLineExtras.commands`: `session`, `say`…).
  static let commands: [Command] = AppExtras.commandLine?.commands(ownCommands) ?? ownCommands

  private static let ownCommands: [Command] = [
    Command(name: "help", usage: "help", summary: "Lists the commands.") { dew, _ in Output(dew.helpText(), data: commands.map { ["command": $0.name, "usage": $0.usage, "summary": $0.summary] }) },
    Command(name: "version", usage: "version", summary: "Dew's version.") { _, _ in
      Output("Dew \(AppVersion.display())", data: ["version": AppVersion.display(), "build": orNull(AppVersion.build())])
    },
    Command(name: "status", usage: "status", summary: "Account, windows, the workspace and page in front, what's open over them.") { dew, _ in try dew.status() },
    Command(name: "windows", usage: "windows", summary: "The open windows (each shows one workspace).") { dew, _ in try dew.windows() },
    Command(name: "workspaces", usage: "workspaces [new <title> [--private] [--icon <emoji>] [--background] | new --temporary (Junk drawer) | go <ws> | rename <ws> <title> | archive <ws> | unarchive <ws> | delete <ws> | next | previous]",
            summary: "Lists the workspaces, or makes, opens, renames, archives, brings back or deletes one.") { dew, args in try dew.workspaces(args) },
    Command(name: "tabs", usage: "tabs [--workspace <ws> | --all]", summary: "Lists the pages of the workspace in front (or another, or all).") { dew, args in try dew.tabs(args) },
    Command(name: "tab", usage: "tab [<page>] | rename <page> [<title>] | move <page> <ws>", summary: "One page: its title, URL, state. rename gives it a name of its own (none: its site's title); move sends it to another workspace.") { dew, args in try dew.tabInfo(args) },
    Command(name: "open", usage: "open <url or search> [--side] [--background] [--workspace <ws>] [--wait] [--settled] [--timeout s]",
            summary: "Opens a new page (as a side page with --side; without switching to it with --background).") { dew, args in try await dew.open(args) },
    Command(name: "go", usage: "go <page> [--settled] [--timeout s]", summary: "Switches to a page (and its workspace). In a session in Agents, one of your own pages takes the person to it in your chat: only when they asked to see it.") { dew, args in try await dew.go(args) },
    Command(name: "navigate", usage: "navigate <url or search> [--tab <page>] [--in-place] [--wait] [--settled] [--timeout s]",
            summary: "Loads a URL in a page (the active one by default).") { dew, args in try await dew.navigate(args) },
    Command(name: "back", usage: "back [--tab <page>] [--in-place] [--wait] [--settled] [--timeout s]", summary: "Goes back in a page's history.") { dew, args in try await dew.history(args, forward: false) },
    Command(name: "forward", usage: "forward [--tab <page>] [--in-place] [--wait] [--settled] [--timeout s]", summary: "Goes forward in a page's history.") { dew, args in try await dew.history(args, forward: true) },
    Command(name: "reload", usage: "reload [--tab <page>] [--in-place] [--hard] [--wait] [--settled] [--timeout s]", summary: "Reloads a page.") { dew, args in try await dew.reload(args) },
    Command(name: "wait", usage: "wait [--tab <page>] [--settled] [--timeout s]",
            summary: "Waits until a page is done loading. It can't see a navigation that hasn't begun: click, type and key take --wait for that. --settled: until it's quiet too (no requests, the DOM still, a frame drawn; 10 s by default).") { dew, args in
      if args.has("settled") { return try await dew.waitSettled(args) }
      let page = try await dew.waitForLoad(dew.tab(args[option: "tab"], popups: true), timeout: dew.timeout(args))
      let loaded = Output("loaded: \(page.url?.absoluteString ?? "")", data: ["id": page.id.uuidString, "url": orNull(page.url?.absoluteString)])
      return dew.notingErrorCard(page, loaded) ?? loaded
    },
    Command(name: "close", usage: "close [<page>…] [--in-place]", summary: "Marks pages done (the active one by default); dew run undoLastAction brings them back.") { dew, args in try await dew.close(args) },
    Command(name: "tasks", usage: "tasks [--all] | unload <page>… | end <process id>…",
            summary: "Task Manager: each loaded page's, extension's and Dew's own memory and CPU, heaviest first (--all for every one). unload frees pages (they load again when opened); end ends a page's or extension's process (its pages load again when shown).") { dew, args in try await dew.tasks(args) },
    Command(name: "commands", usage: "commands [<search>] [--all]",
            summary: "The command bar's commands: id, title, shortcut (--all: shortcut-only ones too).") { dew, args in try dew.listCommands(args) },
    Command(name: "run", usage: "run <command id or title> [--tab <page> | --workspace <ws>]", summary: "Runs a command, as picking it in the command bar does; on a named page or workspace (for the commands that take one) instead of what's in front.") { dew, args in try await dew.asAgentInput { try await dew.runCommand(args) } },
    Command(name: "press", usage: "press <keys>", summary: "Does what a shortcut does in Dew (cmd+t, shift+cmd+n, D…); keys Dew doesn't use go to the page.") { dew, args in try await dew.asAgentInput { try await dew.press(args) } },
    Command(name: "settings", usage: "settings [<search>] | get <key> [<item>] | set <key> [<item>] <value> | remove <key> <item> | open [<section>]",
            summary: "Lists, reads and changes settings, or opens the Settings window. A list (site-search: your Site Search keywords) changes an item at a time: set site-search <keyword> <address with %s>, remove site-search <keyword>; set site-search-built-in <keyword> off|on turns one of Dew's own off or on.") { dew, args in try dew.settings(args) },
    Command(name: "shortcuts", usage: "shortcuts [<search>] | set <command> <keys>… | add <command> <keys> | remove <command> <keys> | reset [<command> | --all] | like <browser> [--dry-run]",
            summary: "Lists and changes keyboard shortcuts.") { dew, args in try dew.shortcuts(args) },
    Command(name: "buttons", usage: "buttons [list] | add <command> [--in top|pill|sidebar|sidebar-bottom|sidebar-actions|page-row] [--after <button>] | hide <button> [--in …] | show <button> [--in …] [--after …] | move <button> --in … [--after <button>] | reset | icon <button> <SF Symbol name, emoji, custom:<id> or default> | reset-icons",
            summary: "Lists the buttons in the top bar, the title pill, the sidebar and on every page's row, and adds, hides, shows, moves or resets them, as Customize Buttons does, or sets a command's icon everywhere it shows (with Undo).") { dew, args in try dew.buttons(args) },
    Command(name: "symbol", usage: "symbol [list] | draw --svg <svg> [--name <name>]",
            summary: "Drawn icons: list them, or draw one from a small SVG (a 120 × 120 box, lines in black, white to cut) and see it beside SF Symbols with what it measured. A drawing is a draft until dew buttons icon <button> custom:<id> puts it on a button.") { dew, args in try await dew.symbol(args) },
    Command(name: "setup", usage: "setup [digest [--budget n] | pages <group>… | check <plan> | apply <plan> | undo]",
            summary: "Set up with Dew: what setup sees (every workspace and page it may change, with ids), a plan checked or applied as Dew Agent's would be, or the last setup undone.") { dew, args in try dew.setup(args) },
    Command(name: "history", usage: "history [<search>] [--limit n]", summary: "Pages you've visited, most visited first.") { dew, args in try dew.historyList(args) },
    // Tips, for tests and for seeing why a hint did or didn't show (DewCommands+Hints.swift)
    Command(name: "hints", usage: hintsUsage,
            summary: "Tips (the tour and the hints): their state as the engine has it (what's showing, open chances, the tour's step, why it's quiet), "
              + "fire: an event as if the person had done it, advance: moves Tips' clock (use: as if Dew was used meanwhile), reset: Reset tips.") { dew, args in
      try dew.hints(args)
    },
    Command(name: "batch", usage: "batch [<file> | -] [--keep-going] [--timeout s] [--max-chars n]",
            summary: "Runs many commands in one call, in order: one per line as typed after dew, or JSON lines {\"args\": […]}. Stops at the first that fails (--keep-going: runs the rest).") { _, _ in
      // `handle` runs it: it answers with every step's output and its own exit status.
      throw Failure("batch runs from handle")
    },
    Command(name: "catalog", usage: "catalog", summary: "The commands as JSON, for dew mcp.") { dew, _ in try dew.catalogOutput() },
    // Agents' skill, and connecting the ones on this Mac (DewCommands+Skill.swift, DewCommands+Connect.swift).
    Command(name: "skill", usage: "skill [print | install [claude | codex]… [--project] [--force] | agents-md]",
            summary: "The skill that teaches Claude Code and Codex to use dew: prints it, installs it (~/.claude/skills, ~/.agents/skills; the project's with --project), or prints lines for an AGENTS.md.") { dew, args in try dew.skill(args) },
    Command(name: "connect", usage: "connect [<agent>…] [--mcp | --no-mcp] [--project] [--dry-run] [--yes] [--replace]",
            summary: "Connects your AI agents to Dew: puts dew on the PATH, links Dew's skill into ~/.claude/skills (Claude Code) and "
              + "~/.agents/skills (the others read it), and adds dew mcp where an agent has no shell (Claude Desktop). Shows the plan "
              + "first. Agents: claude-code, codex, cursor, gemini, opencode, devin (or windsurf), vscode, claude-desktop; the ones on "
              + "this Mac by default.") { dew, args in try await dew.connect(args, remove: false) },
    Command(name: "disconnect", usage: "disconnect [<agent>…] [--project] [--dry-run] [--yes]",
            summary: "Takes out what dew connect added: Dew's skill links and dew MCP entries, nothing else.") { dew, args in try await dew.connect(args, remove: true) },
    // Page content and input (DewCommands+Page.swift)
    Command(name: "js", usage: "js <script | -> [--tab <page>] [--in-place] [--max-chars n] [--offset n]", summary: "Runs JavaScript in a page and prints the result (promises are awaited).") { dew, args in try await dew.javaScript(args) },
    Command(name: "text", usage: "text [--tab <page>] [--selector css] [--markdown [--full]] [--all-text] [--max-chars n] [--offset n]",
            summary: "A page's text (or one element's), without text a person can't see; --markdown: the main content as markdown "
              + "(--full: the whole page); --all-text keeps hidden text; --max-chars and --offset give part of it. Untrusted page content: a header says where it's from.") { dew, args in
      try await dew.text(args, html: false)
    },
    Command(name: "html", usage: "html [--tab <page>] [--selector css] [--all-text] [--max-chars n] [--offset n]",
            summary: "A page's HTML (or one element's), without hidden elements or comments (--all-text keeps them). Untrusted page content.") { dew, args in
      try await dew.text(args, html: true)
    },
    Command(name: "snapshot", usage: "snapshot [--tab <page>] [--all] [--diff] [--max-chars n]",
            summary: "A compact page model for agents: what's on screen (--all: the whole page) in order, its links, buttons and fields with refs for click / type (@3) and their values and states, headings, landmarks, text, and which frames it could see into. --diff: only what changed since the page's last snapshot.") { dew, args in try await dew.snapshot(args) },
    Command(name: "elements", usage: "elements [--tab <page>] [--all] [--max-chars n] [--offset n]",
            summary: "The links, buttons and fields on screen in a page, with the refs dew snapshot gives them, for click / type (@3).") { dew, args in try await dew.elements(args) },
    Command(name: "click", usage: "click <@n | css | text=… | x,y> [--tab <page>] [--in-place] [--right] [--double] [--wait] [--settled] [--timeout s]",
            summary: "Clicks in a page: a ref from `dew snapshot` (refused if stale or covered), a CSS selector, a text, or a point (CSS pixels). --wait: and waits for the page it leads to; --settled: until the page is quiet.") { dew, args in try await dew.click(args) },
    Command(name: "select", usage: "select <@n | css | text=… | x,y> <option> [--tab <page>] [--in-place] [--wait] [--settled] [--timeout s]",
            summary: "Picks an option of a drop-down list (<select>) by its text or value, as dew snapshot lists them on the list's line; the page sees input and change, as when a person picks it.") { dew, args in try await dew.select(args) },
    Command(name: "type", usage: "type <text> [--into <@n | css>] [--tab <page>] [--in-place] [--submit] [--wait] [--settled] [--timeout s]",
            summary: "Types text into a page's focused field (or the one given); --submit presses Return after. --wait: and waits for the page it leads to; --settled: until the page is quiet.") { dew, args in try await dew.type(args) },
    Command(name: "key", usage: "key <keys> [--tab <page>] [--in-place] [--wait] [--settled] [--timeout s]",
            summary: "Presses keys in a page (enter, escape, tab, cmd+a, down…). --wait: and waits for the page it leads to; --settled: until the page is quiet.") { dew, args in try await dew.key(args) },
    Command(name: "scroll", usage: "scroll [<dy> | top | bottom] [--tab <page>] [--in-place] [--selector css]",
            summary: "Scrolls a page (CSS pixels; negative is up).") { dew, args in try await dew.scroll(args) },
    Command(name: "tools", usage: "tools [--tab <page>] | tools call <name> [<json input>] [--tab <page>] [--in-place] [--timeout s]",
            summary: "The tools the page itself offers agents (WebMCP): lists them with their parameters, or calls one with a JSON object of them and prints what it returns (untrusted page content).") { dew, args in try await dew.tools(args) },
    Command(name: "dialog", usage: String(DewCommands.dialogUsage.dropFirst(4)),
            summary: "A question over a page (an alert, a permission, a confirmation): shows what's asking, or answers it. A page's "
              + "permission (the camera, notifications…) is only turned down (dismiss) or put to the person (ask): only they allow it.") { dew, args in
      try await dew.dialog(args)
    },
    // A local page's project (DewCommands+LocalProjects.swift)
    Command(name: "project", usage: "project [--folder <path>]",
            summary: "The local pages Dew has open that a folder's project serves (this folder by default): what serves each, and the errors they threw when the project's card watches for errors (file:line through its source maps).") { dew, args in try await dew.project(args) },
    // A page's console and requests, as files (DewCommands+Logs.swift)
    Command(name: "console", usage: "console [--tab <page>] [--level debug|info|warning|error] [--since 30s|14:02:03|last|load] [--follow [--timeout s]] [--jsonl] [-o file] [--reload [--in-place]] [--stop] [--max-chars n] [--offset n]",
            summary: "A page's console (messages, errors with their stacks) written to a file in $TMPDIR/dew/: prints its path and a summary. Watching starts with the first look; --follow streams. Secrets in addresses are left out.") { dew, args in try await dew.console(args) },
    Command(name: "network", usage: "network [--tab <page>] [--failed] [--since 30s|14:02:03|last|load] [--follow [--timeout s]] [--har | --jsonl] [--bodies [--body-limit bytes]] [-o file] [--reload [--in-place]] [--stop] [--max-chars n] [--offset n]",
            summary: "A page's requests (method, URL, status, type, size, time) written to a file in $TMPDIR/dew/ (--har: a HAR): prints its path and a summary. Cookies, credentials and tokens are left out.") { dew, args in try await dew.network(args) },
    // Screen and the app's own UI (DewCommands+Screen.swift)
    Command(name: "screenshot", usage: "screenshot [<file.png>] [--tab <page> | --page] [--window n] [--full] [--cursor]",
            summary: "A PNG of the window as it looks (pages included), or of one page (--page, --tab; --full: all of it). Neither shows the agent's pointer or what's pointed out over the page; --cursor draws them into a page's.") { dew, args in try await dew.screenshot(args) },
    Command(name: "ui", usage: uiUsage,
            summary: "Dew's own UI: its state from the app (windows, sidebar, the command bar's text and rows, the modal, Settings' tab, questions, menus, the focused field), and clicks and scrolling (window points), typing and keys into it. With Dew in the background a click on a menu lists its items instead of opening it; pick runs one.") { dew, args in try await dew.asAgentInput { try await dew.ui(args) } },
    Command(name: "modal", usage: "modal [close]", summary: "What's open over the window (command bar, Settings, an alert), or closes it.") { dew, args in try dew.modal(args) },
    Command(name: "ask-human", usage: "ask-human <message> [--point <@n | css | text=… | x,y | x,y,w,h>] [--tab <page>] [--reply] [--timeout s]",
            summary: "Asks the person to do a step on a page (sign in, 2FA, a CAPTCHA…): a banner with Done and Can't; --point shows them where. Waits for the answer (exit 0, 11 can't, 6 timeout).") { dew, args in
      try await dew.askHuman(args)
    },
    Command(name: "point", usage: "point <@n | css | text=… | x,y | x,y,w,h> [\"label\" | --note \"text\" [--arrow] [--at x,y] [--site]] [--id name] [--for s] [--tab <page>] | point --ui <control> [\"label\" | --note \"text\"] [--for s] [--window n] | point --ui | point --clear [id] | point",
            summary: "Points something out to the person: a box with a short label, a note beside it, or a note with an arrow, drawn by Dew over the page (not in it). Goes after --for (120 s), on a new page, or with --clear; no args lists them. --ui points at one of Dew's own controls instead (30 s); dew point --ui lists them.") { dew, args in
      try await dew.pointOut(args)
    },
    Command(name: "focus", usage: "focus", summary: "Brings Dew to the front.") { dew, _ in
      try dew.delegate?.services?.windows.showActiveWindow() ?? { throw Failure("no window") }()
      NSApp.activate()
      return Output("Dew is in front.")
    },
    Command(name: "quit", usage: "quit", summary: "Quits Dew.") { _, _ in
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(200))
        NSApp.terminate(nil)
      }
      return Output("Quitting Dew.")
    },
  ]

  // MARK: Status

  func status() throws -> Output {
    let app = try app
    let signedIn = app.backend?.account.isSignedIn ?? false
    var lines = ["Dew \(AppVersion.display())"]
    lines.append("account     " + (app.requiresSignIn ? "signed out (sign in in the app)" : signedIn ? "signed in" : "no account"))
    let open = app.allWindows
    lines.append("windows     \(open.count)")
    let workspace = app.currentWorkspace
    // A private workspace: counted, never named or numbered.
    let hidesWorkspace = Self.holdsPrivatePages && workspace?.isPrivate == true
    lines.append("workspace   " + (workspace.map { ws in
      let pages = "\(ws.tabs.count) \("page".pluralize(count: ws.tabs.count))"
      return hidesWorkspace ? "\(Self.privateWorkspaceName) (\(pages))" : "\(ws.displayTitle) (\(Self.shortID(ws.id)), \(pages))"
    } ?? "none"))
    // A private page is counted, never named (`refusePrivatePage`).
    let hides: (TabSummary) -> Bool = { Self.holdsPrivatePages && Self.isPrivatePage($0, app: app) }
    let active = (app.activeTabID ?? app.primaryTabID).flatMap(app.tab)
    lines.append("page        " + (active.map { hides($0) ? Self.privatePageName : $0.isFreshNewPage ? "New Page"
      : "\(Self.clip($0.overriddenTitle ?? $0.title)) — \($0.url?.absoluteString ?? "")" } ?? "none"))
    if let side = app.secondaryTabID.flatMap(app.tab) {
      lines.append("side page   " + (hides(side) ? Self.privatePageName : "\(Self.clip(side.overriddenTitle ?? side.title)) — \(side.url?.absoluteString ?? "New Page")"))
    }
    let overlays = overlayDescriptions(app)
    lines.append("open over   " + (overlays.isEmpty ? "nothing" : overlays.joined(separator: ", ")))
    lines.append("in front    " + (NSApp.isActive ? "yes" : "no (Dew is in the background)"))
    let freezes = DewEngineBootstrap.pumpFreezes(app.engine)
    lines.append("engine      " + Self.pumpFreezeLine(freezes))
    let mainFreezes = DewEngineBootstrap.mainFreezes(app.engine)
    lines.append("main thread " + Self.mainFreezeLine(mainFreezes))
    var data: [String: Any] = ["version": AppVersion.display(), "signedIn": signedIn, "requiresSignIn": app.requiresSignIn]
    data["setupShowing"] = app.onboarding != nil
    data["windows"] = open.count
    data["workspace"] = orNull(workspace.map { ws -> [String: Any] in
      hidesWorkspace ? ["private": true] : ["id": ws.id.uuidString, "title": ws.displayTitle]
    })
    data["activeTab"] = orNull(active.map { page -> [String: Any] in
      hides(page) ? ["private": true] : ["id": page.id.uuidString, "title": page.overriddenTitle ?? page.title, "url": orNull(page.url?.absoluteString)]
    })
    data["sideTab"] = orNull(app.secondaryTabID.flatMap(app.tab).map { side -> Any in hides(side) ? ["private": true] : side.id.uuidString })
    data["overlays"] = overlays
    data["active"] = NSApp.isActive
    data["focusedArea"] = app.focusedArea.rawValue
    data["focusMode"] = app.chrome.focusMode
    data["sidebarShowing"] = app.chrome.leftPanelShowing
    data["pumpFreezes"] = Self.pumpFreezeData(freezes)
    data["pumpStats"] = DewEngineBootstrap.pumpStatus(app.engine)
    data["mainFreezes"] = Self.mainFreezeData(mainFreezes)
    return Output(lines.joined(separator: "\n"), data: data)
  }

  /// The freeze heartbeat's count of long engine turns (pages stop answering while one runs) and its last report.
  static func pumpFreezeLine(_ freezes: [String: Any]) -> String {
    let long = (freezes["longTurns"] as? Int) ?? 0
    var line = long == 0 ? "no long pump turns" : "\(long) pump \("turn".pluralize(count: long)) of 2 s or more"
    if let longest = freezes["longestTurnMs"] as? Double, long > 0 { line += String(format: " (longest %.1f s)", longest / 1000) }
    if let writes = freezes["longPipeWrites"] as? Int, writes > 0 {
      line += "; \(writes) browser-pipe \("write".pluralize(count: writes)) of 2 s or more"
    }
    if let last = freezes["lastReport"] as? [String: Any], let at = last["at"] as? Date {
      let time = at.formatted(date: .omitted, time: .standard)
      line += "; freeze report #\((last["number"] as? Int) ?? 0) in \((last["log"] as? String) ?? "dew-engine.log") at \(time)"
    }
    return line
  }

  /// The main-thread freeze recorder's counts, and how late key presses reached the main thread.
  static func mainFreezeLine(_ freezes: [String: Any]) -> String {
    guard freezes["installed"] as? Bool == true else { return "freeze recorder off (DEW_NO_MAIN_FREEZE=1, or it couldn't start)" }
    let count = (freezes["freezes"] as? Int) ?? 0
    var line = count == 0 ? "no freezes of 250 ms or more" : "\(count) \("freeze".pluralize(count: count)) of 250 ms or more"
    if let longest = freezes["longestMs"] as? Double, count > 0 { line += String(format: " (longest %.2f s)", longest / 1000) }
    if let recorded = freezes["recorded"] as? Int, recorded > 0 {
      line += "; \(recorded) recorded with stacks"
      if let skipped = freezes["notRecorded"] as? Int, skipped > 0 { line += ", \(skipped) past the hourly limit" }
    }
    if let key = (freezes["input"] as? [String: Any])?["key"] as? [String: Any], let keys = key["count"] as? Int, keys > 0,
       let delays = key["delays"] as? [String: Int] {
      let late = ["<250ms", "<500ms", "<1s", ">=1s"].reduce(0) { $0 + (delays[$1] ?? 0) }
      line += "; \(late) of \(keys) key \(keys == 1 ? "press" : "presses") reached it 100 ms late or more"
    }
    return line
  }

  static func pumpFreezeData(_ freezes: [String: Any]) -> [String: Any] { isoDate(freezes, in: "lastReport") }

  /// `--json` can't carry a Date: the counts' start and the last record's time as ISO 8601.
  static func mainFreezeData(_ freezes: [String: Any]) -> [String: Any] {
    var data = isoDate(freezes, in: "lastRecord")
    if let since = freezes["since"] as? Date { data["since"] = ISO8601DateFormatter().string(from: since) }
    return data
  }

  private static func isoDate(_ freezes: [String: Any], in key: String) -> [String: Any] {
    var data = freezes
    if var last = freezes[key] as? [String: Any], let at = last["at"] as? Date {
      last["at"] = ISO8601DateFormatter().string(from: at)
      data[key] = last
    }
    return data
  }

  /// What covers the window: the command system's modal (the command bar with its text and highlighted row, Settings
  /// and its tab, an alert), page questions, toasts, menus. `dew ui state` has all of it as data.
  func overlayDescriptions(_ app: AppState) -> [String] {
    var items: [String] = []
    if let modal = app.commandSystem?.env.modals.modal {
      if let model = app.commandSystem?.currentLazySearchModel {
        let bar = Self.commandBar(model)
        let row = bar.selected.flatMap { n in bar.rows.first { $0.index == n } }
        items.append("command bar \"\(bar.text)\" (\(bar.rowCount) rows\(row.map { ", \($0.index) selected: \($0.title)" } ?? ""))")
      } else {
        items.append(Self.modalName(modal, shown: app.commandSystem?.env.modals.shownPreferencesCategory))
      }
    }
    items += questionPresenters(app).flatMap(\.all).map { "question: \(Self.questionName($0))" }
    items += app.toasts.visibleToasts.map { "toast: \($0.title)" }
    items += openMenus.map { "menu: \($0.title.isEmpty ? "(untitled)" : $0.title)" }
    return items
  }

  static func modalName(_ modal: Modal, shown: PreferencesCategory? = nil) -> String {
    if case .accountPreferences(let category) = modal { return "Settings › \((shown ?? category ?? .general).name)" }
    let mirror = Mirror(reflecting: modal)
    guard let child = mirror.children.first, let label = child.label else { return "\(modal)" }
    if label == "lazySearch" { return "command bar" }
    return label
  }

  static func questionName(_ modal: ModalPresenter.Modal) -> String {
    switch modal {
    case .confirmation(let c): return "\(c.title) — \(c.message) [\(c.buttons.map(\.title).joined(separator: " | "))]"
    case .jsDialog(let r, _): return "page \(r.kind): \(r.message)"
    case .permission(let r, _): return "\(r.origin?.host ?? "a page") wants \(DewPermissionPrompts.wants(r.kinds))"
    case .mediaCapture(let r, _, _): return "\(r.origin?.host ?? "a page") wants \(DewPermissionPrompts.wants(r.kinds))"
    case .httpAuth(let r): return "sign-in for \(r.origin?.host ?? "a site")"
    case .externalProtocol(let r): return "open \(r.url.scheme ?? "an app") link"
    case .deviceChooser(let r):
      let s = r.state
      return "\(s.title) [\(s.options.isEmpty ? (s.isScanning ? s.scanningLabel : s.noOptionsText) : s.options.map(\.name).joined(separator: " | "))]"
    case .passkey(let r):
      let s = r.state
      return "\(s.rpID.isEmpty ? "a page" : s.rpID) asks \(s.isCreate ? "to create a passkey" : "for a passkey") (\(s.step.rawValue)); only the person can go on, dew dialog dismiss cancels it"
    case .fillAsk(let r): return "\(r.title): only the person can go on (Touch ID), dew dialog dismiss cancels it"
    case .fileAccess(let r): return "\(r.origin?.host ?? "a page") asks about files (\(r.kind.rawValue)): \(r.files.map(\.name).joined(separator: ", "))"
    case .popup(let b, _): return "popup \(b.state.url?.host ?? "")"
    case .whatsNew: return "What's new"
    case .setupPreview: return "Set Up with Dew's preview (only the person can answer this)"
    // As the agent is told of it: a password manager unnamed (its card names it to the person).
    case .agentPermission(let q):
      return "\(AgentPermissionModalView.asker(q.agent)) wants to \(AgentQuestion.wants(q.kind, q.site, title: q.title, toAgent: true)) (only the person can answer this)"
    case .agentSwitch(let q): return "\(AgentSwitchQuestion.title(q.agent)) (only the person can answer this)"
    case .agentFiles(let q): return "\(q.title) (only the person can answer this)"
    }
  }

  func windows() throws -> Output {
    let app = try app
    let open = app.allWindows
    var rows: [[String]] = []
    var data: [[String: Any]] = []
    for (i, window) in open.enumerated() {
      let controller = delegate?.services?.windows.controller(of: window)
      let frame = controller?.window?.frame ?? .zero
      let isActive = window === app.activeApp
      rows.append(["\(i + 1)", isActive ? "*" : "", Self.shownWorkspaceName(window.currentWorkspace) ?? "—",
                   "\(Int(frame.width))×\(Int(frame.height))", controller?.window?.isVisible == true ? "" : "hidden"])
      let hidden = Self.holdsPrivatePages && window.currentWorkspace?.isPrivate == true
      data.append(["number": i + 1, "active": isActive, "workspace": orNull(hidden ? nil : window.currentWorkspace?.id.uuidString),
                   "title": orNull(Self.shownWorkspaceName(window.currentWorkspace)),
                   "frame": ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]])
    }
    return Output(Self.table(rows), data: data)
  }

  // MARK: Workspaces

  func workspaces(_ args: DewArguments) throws -> Output {
    let app = try app
    guard let verb = args.positionals.first else {
      let list = try listedWorkspaces()
      var rows: [[String]] = []
      var data: [[String: Any]] = []
      for (i, w) in list.enumerated() {
        var flags: [String] = []
        if w.id == app.currentWorkspaceID { flags.append("current") }
        if w.isPrivate { flags.append("private") }
        if w.isSpecial { flags.append("special") }
        if w.isQuick { flags.append("quick") }
        if w.isAgents { flags.append("agents") }
        // A private workspace: counted, its number kept (`--workspace 3` still names it), never its name or id.
        if Self.holdsPrivatePages, w.isPrivate {
          rows.append(["\(i + 1)", "", Self.privateWorkspaceName, "\(w.tabCount) \("page".pluralize(count: w.tabCount))", flags.joined(separator: ",")])
          data.append(["number": i + 1, "pages": w.tabCount, "flags": flags])
          continue
        }
        rows.append(["\(i + 1)", Self.shortID(w.id), "\(w.icon) \(w.title)", "\(w.tabCount) \("page".pluralize(count: w.tabCount))", flags.joined(separator: ",")])
        data.append(["number": i + 1, "id": w.id.uuidString, "title": w.title, "icon": w.icon, "pages": w.tabCount, "flags": flags])
      }
      return Output(Self.table(rows), data: data)
    }
    try requireBrowser()
    let rest = Array(args.positionals.dropFirst())
    switch verb.lowercased() {
    case "new", "create":
      // A temporary workspace asked for is Quick, the one inbox for pages without a home, so scripts that ask for one
      // keep working. Its name, icon and profile are Dew's; it switches as `go` does (no Lazy Search), unless
      // --background.
      if args.has("temporary") {
        guard !args.has("private") else {
          throw Failure("\(Workspace.quickTitle) isn't private: use --private alone for a private workspace", code: 2)
        }
        let quick = app.actions.ensureQuick()
        if !args.has("background") { app.goToWorkspace(quick.id, opensNewPage: false) }
        return Output("pages without a home go in \(Workspace.quickTitle) (\(Self.shortID(quick.id)))", data: ["id": quick.id.uuidString, "quick": true])
      }
      let title = rest.joined(separator: " ")
      guard let id = app.createWorkspace(title: title.isEmpty ? "New Workspace" : title, icon: args[option: "icon"] ?? "",
                                         isPrivate: args.has("private"), switchTo: !args.has("background"))
      else { throw Failure("couldn't make a workspace") }
      return Output("made workspace \(Self.shortID(id))", data: ["id": id.uuidString])
    case "go", "open", "switch":
      let w = try namedWorkspace(rest, "go")
      // A hub session's Agents is its page (`dew go`), not the hub's own main page as the person left it.
      if sessionThread != nil, w.id == Workspace.agentsWorkspaceId { throw Self.sessionShowsItsPageWithGo }
      app.goToWorkspace(w.id, opensNewPage: false)
      return Output("now in \(w.title)", data: ["id": w.id.uuidString])
    case "rename":
      guard rest.count >= 2 else { throw Failure("usage: dew workspaces rename <ws> <title>", code: 2) }
      let w = try workspace(rest[0], partialTitles: false)
      guard let model = app.library.workspace(withID: w.id) else { throw Failure("that workspace is gone") }
      app.actions.editWorkspace(model, title: rest.dropFirst().joined(separator: " "))
      return Output("renamed to \(model.displayTitle)", data: ["id": w.id.uuidString, "title": model.displayTitle])
    case "archive":
      let w = try namedWorkspace(rest, "archive", partialTitles: false)
      guard !w.isBuiltIn else { throw Failure("\(w.title) is one of Dew's own and can't be archived") }
      app.archiveWorkspace(w.id)
      return Output("archived \(w.title)", data: ["id": w.id.uuidString])
    case "unarchive":
      let w = try namedWorkspace(rest, "unarchive")
      app.unarchiveWorkspace(w.id)
      return Output("brought back \(w.title)", data: ["id": w.id.uuidString])
    case "delete":
      let w = try namedWorkspace(rest, "delete", partialTitles: false)
      guard !w.isBuiltIn else { throw Failure("\(w.title) is one of Dew's own and can't be deleted") }
      app.deleteWorkspace(w.id, undoable: true)
      return Output("deleted \(w.title) (dew run undoLastAction brings it back)", data: ["id": w.id.uuidString])
    case "next":
      app.actions.goToNextWorkspace(opensNewPage: false)
      return Output("now in \(app.currentWorkspace?.displayTitle ?? "—")")
    case "previous", "prev":
      app.actions.goToPreviousWorkspace(opensNewPage: false)
      return Output("now in \(app.currentWorkspace?.displayTitle ?? "—")")
    default:
      throw Failure("no workspaces command \"\(verb)\"", code: 2)
    }
  }

  /// The workspace a verb names. Never a default: `dew workspaces delete` on its own mustn't take the one in front.
  /// ("current" says it outright.)
  func namedWorkspace(_ rest: [String], _ verb: String, partialTitles: Bool = true) throws -> WorkspaceSummary {
    guard let ref = rest.first else { throw Failure("usage: dew workspaces \(verb) <ws>", code: 2) }
    return try workspace(ref, partialTitles: partialTitles)
  }

  // MARK: Pages

  func tabs(_ args: DewArguments) throws -> Output {
    let app = try app
    // A job's worker: its own folder's pages, numbered as it names them (`resolveOwn`), whatever workspace is in front.
    if let own = ownThreadPages() {
      var rows: [[String]] = []
      var data: [[String: Any]] = []
      for (i, page) in own.enumerated() {
        guard let t = app.tab(page.id) else { continue }
        if Self.holdsPrivatePages, Self.isPrivatePage(t, app: app) {
          let (row, entry) = Self.privateTabRow(number: i + 1)
          rows.append(row)
          data.append(entry)
          continue
        }
        let (row, entry) = tabRow(t, number: i + 1, app: app)
        rows.append(row)
        data.append(withPopupRows(entry, over: t, rows: &rows, app: app))
      }
      return rows.isEmpty ? Output("no pages", data: data) : Output(Self.table(rows), data: data)
    }
    let workspaces: [WorkspaceSummary] = args.has("all") ? try listedWorkspaces() : [try workspace(args[option: "workspace"])]
    var rows: [[String]] = []
    var data: [[String: Any]] = []
    for w in workspaces {
      let name = Self.holdsPrivatePages && w.isPrivate ? Self.privateWorkspaceName : "\(w.icon) \(w.title)"
      if workspaces.count > 1 { rows.append(["", "", name.uppercased()]) }
      let numbered = w.id == app.currentWorkspaceID
      for (i, t) in try listedTabs(in: w.id).enumerated() {
        // A private page: counted, its number kept so the others' stay as `tab` resolves them, never named.
        if Self.holdsPrivatePages, Self.isPrivatePage(t, app: app) {
          let (row, entry) = Self.privateTabRow(number: numbered ? i + 1 : nil)
          rows.append(row)
          data.append(entry)
          continue
        }
        let (row, entry) = tabRow(t, number: numbered ? i + 1 : nil, app: app)
        rows.append(row)
        data.append(withPopupRows(entry, over: t, rows: &rows, app: app))
      }
    }
    if rows.isEmpty { return Output("no pages", data: data) }
    return Output(Self.table(rows), data: data)
  }

  /// A page's `dew tabs` entry with its pop-ups and Peeks (`popups` in its data), their rows added under its own.
  private func withPopupRows(_ entry: [String: Any], over t: TabSummary, rows: inout [[String]], app: AppState) -> [String: Any] {
    let popups = popupRows(over: t, app: app)
    guard !popups.isEmpty else { return entry }
    rows.append(contentsOf: popups.map(\.row))
    var entry = entry
    entry["popups"] = popups.map(\.data)
    return entry
  }

  func tabInfo(_ args: DewArguments) throws -> Output {
    if let verb = args.positionals.first?.lowercased(), verb == "rename" || verb == "move" {
      return try changeTab(verb, Array(args.positionals.dropFirst()))
    }
    let app = try app
    let t = try tab(args.positionals.first ?? args[option: "tab"])
    let (_, data) = tabRow(t, number: nil, app: app)
    let tab = try browserTab(t)
    let state = app.runtime.browser(for: tab)?.state
    var info = data
    info["canGoBack"] = state?.canGoBack ?? false
    info["canGoForward"] = state?.canGoForward ?? false
    info["zoom"] = tab.liveState.zoomLevel
    let lines = [
      "\(t.overriddenTitle ?? t.title)", t.url?.absoluteString ?? "New Page", "id \(t.id.uuidString)",
      (data["flags"] as? [String]).map { $0.isEmpty ? "" : $0.joined(separator: ", ") } ?? "",
    ].filter { !$0.isEmpty }
    return Output(lines.joined(separator: "\n"), data: info)
  }

  /// `tab rename <page> [<title>]` (no title: its site's title again) and `tab move <page> <ws>`: what the Rename page and
  /// Move page pickers do, with the value given, for an agent that can't type into them.
  func changeTab(_ verb: String, _ rest: [String]) throws -> Output {
    try requireBrowser()
    let app = try app
    if verb == "rename" {
      guard let ref = rest.first else { throw Failure("usage: dew tab rename <page> [<title>]", code: 2) }
      let t = try tab(ref)
      let title = rest.dropFirst().joined(separator: " ")
      app.renameTab(t.id, title: title)
      let now = app.tab(t.id).map { $0.overriddenTitle ?? $0.title } ?? title
      return Output(title.trimmingCharacters(in: .whitespaces).isEmpty ? "\(now): its own title again" : "renamed to \(now)",
                    data: ["id": t.id.uuidString, "title": now])
    }
    guard rest.count >= 2 else { throw Failure("usage: dew tab move <page> <ws>", code: 2) }
    let t = try tab(rest[0])
    let w = try workspace(rest.dropFirst().joined(separator: " "), partialTitles: false)
    guard w.id != t.workspaceID else { return Output("it's already in \(w.title)", data: ["id": t.id.uuidString, "workspace": w.id.uuidString]) }
    guard w.archivedAt == nil else { throw Failure("\(w.title) is archived: dew workspaces unarchive brings it back first") }
    // Pages don't cross between incognito and other workspaces (`BrowserActions.canMove`).
    guard t.isPrivate == w.isPrivate else { throw Failure("pages don't move between incognito and other workspaces") }
    // Nor into Agents, whose pages come with its threads (`Workspace.isMoveTarget`).
    guard w.isMoveTarget else { throw Failure("pages don't move into Agents") }
    app.moveTab(t.id, toWorkspace: w.id, stackUndo: false)
    guard app.tab(t.id)?.workspaceID == w.id else { throw Failure("Dew didn't move it") }
    return Output("moved to \(w.title)", data: ["id": t.id.uuidString, "workspace": w.id.uuidString])
  }

  func open(_ args: DewArguments) async throws -> Output {
    try requireBrowser()
    let app = try app
    guard let text = args.rest(from: 0) else { throw Failure("usage: dew open <url or search>", code: 2) }
    let url = try url(from: text)
    if HiddenFromAgents.hides(url) || HiddenFromAgents.hides(URL(string: text)) { throw Failure(HiddenFromAgents.refusal("dew can't open \(url.absoluteString)"), code: HiddenFromAgents.code) }
    let asked = Date()
    // A Dew Agent thread's page: in its folder in Agents, unless another workspace is named. An outside agent's session's
    // page: in its thread's folder there.
    if args[option: "workspace"] == nil, Self.threadPages == nil { try ensureAutomaticSession() }
    let thread = args[option: "workspace"] == nil ? Self.threadPages ?? sessionThreadPlacement : nil
    if let refusal = thread?.refusal { throw Failure(refusal) }
    let named = try args[option: "workspace"].map { try workspace($0).id }
    if named == Workspace.agentsWorkspaceId, Self.threadPages == nil { throw Self.agentsNotAWorkspace }
    let workspaceID = named ?? thread?.workspace ?? sessionWorkspace?.id
    // In a session, never by switching the person's window: the session's own window shows it (`showInSession`).
    let inSession = workspaceID != nil && workspaceID == sessionWorkspace?.id
    let hubSession = thread != nil && Self.threadPages == nil
    guard let id = app.createTab(url: url, options: TabOpenOptions(inSide: args.has("side") && !hubSession, switchToTab: !args.has("background") && !inSession,
                                                                 createLast: true, workspaceID: workspaceID)),
          var summary = app.tab(id) else { throw Failure("couldn't open the page") }
    if let thread {
      thread.place(id)
      summary = app.tab(id) ?? summary
    }
    if inSession, !args.has("background"), !args.has("side") || hubSession { showInSession(id) }
    if hubSession { noteSessionStep("Opened \(Self.clip(AgentSite.shownAddress(url), 80))") }
    try touchPage(summary)
    if args.has("wait") || args.has("settled") { summary = try await waitForLoad(summary, timeout: timeout(args), since: NavigationMark(url: nil, at: asked)) }
    return try await settleAfter(args, summary, began: asked, Output("opened \(Self.shortID(id)) \(url.absoluteString)",
                                                       data: ["id": id.uuidString, "url": summary.url?.absoluteString ?? url.absoluteString]))
  }

  func go(_ args: DewArguments) async throws -> Output {
    let began = Date()
    try requireBrowser()
    var t = try tab(args.positionals.first)
    // A hub session's own page: the person taken to it, in its thread in Agents, as Needs-you's Go to it does
    // (`AgentPresence.showPage`), so an agent can show them a page they asked to see. Not a way to ask them for
    // something: that's `dew ask-human`. Any other page: the plain `goToTab`.
    if AppExtras.commandLine?.goToSessionPage(self, t.id) != true {
      try app.goToTab(t.id)
    }
    if args.has("settled") { t = try await waitForLoad(t, timeout: timeout(args)) }
    return try await settleAfter(args, t, began: began, Output("now on \(Self.clip(t.overriddenTitle ?? t.title))", data: ["id": t.id.uuidString]))
  }

  func navigate(_ args: DewArguments) async throws -> Output {
    let began = Date()
    try requireBrowser()
    let app = try app
    guard let text = args.rest(from: 0) else { throw Failure("usage: dew navigate <url or search>", code: 2) }
    let url = try url(from: text)
    if HiddenFromAgents.hides(url) || HiddenFromAgents.hides(URL(string: text)) { throw Failure(HiddenFromAgents.refusal("dew can't open \(url.absoluteString)"), code: HiddenFromAgents.code) }
    var summary: TabSummary
    // What was over the page before (a javascript: address can open a pop-up, said after as a click's is).
    var before: PopupsBefore?
    var mark = NavigationMark(url: nil)
    var waited: TimeInterval?
    // An agent without a session navigating "the page": a page of its own, in its automatic session, not the person's.
    if args[option: "tab"] == nil { try ensureAutomaticSession() }
    let session = sessionWorkspace
    let own = sessionThreadPages() ?? ownThreadPages()
    let nothingOpen = own.map(\.isEmpty) ?? session.map { $0.tabs.allSatisfy(\.liveState.pendingDeletion) }
      ?? ((app.activeTabID ?? app.primaryTabID) == nil)
    if args[option: "tab"] == nil, nothingOpen {
      // Nothing open: a new page, as the command bar would (in a session, there; a hub session's in its thread's folder).
      let placement = sessionThreadPlacement
      if let refusal = placement?.refusal { throw Failure(refusal) }
      guard let id = app.createTab(url: url, options: TabOpenOptions(switchToTab: session == nil, createLast: true, workspaceID: session?.id)),
            let created = app.tab(id) else {
        throw Failure("couldn't open the page")
      }
      placement?.place(id)
      if placement != nil { noteSessionStep("Opened \(Self.clip(AgentSite.shownAddress(url), 80))") }
      if session != nil { showInSession(id) }
      try touchPage(created)
      summary = created
    } else {
      // An agent naming one of the person's pages: a page of its own at the address, in its chat in Agents (`ownCopy`). A
      // javascript: address runs in a copy of the page that's there.
      let script = url.scheme?.lowercased() == "javascript"
      summary = try tab(args[option: "tab"], at: script ? nil : url, popups: true)
      // A pop-up's own browser loads it as given (not through the page's navigation, which maps Dew's own pages and
      // checks threads): a web address, about: or a javascript: one only.
      if summary.popup != nil, !["http", "https", "about", "javascript"].contains(url.scheme?.lowercased() ?? "") {
        throw Failure("a \(summary.popup?.kind ?? "pop-up") goes only to web addresses: \(url.absoluteString) isn't one", code: 2)
      }
      waited = try await waitForPerson(summary)
      // A javascript: address runs in the page that's there (after the wait: the person may have taken it elsewhere). As
      // on a page, nothing else about a navigation is asked: what reads or acts on the page it lands on asks then.
      if script { try await requireAgentAccess(to: summary) }
      before = popupsBefore(summary)
      mark = try navigationMark(summary)
      agentNavigates(summary)
      if summary.popup != nil {
        // Its own browser: a pop-up has no page of the sidebar to load it in.
        try await browser(summary).load(url)
      } else if DewCaller.current?.copied?.opensAtItsAddress != true {
        app.navigate(tabID: summary.id, to: url)
      }
    }
    if args.has("wait") || args.has("settled") { summary = try await waitForLoad(summary, timeout: timeout(args), since: mark) }
    let output = Self.noting(waited: waited, try await settleAfter(args, summary, began: began,
                                                                   Output("\(summary.popup?.ref ?? Self.shortID(summary.id)) → \(url.absoluteString)",
                                                                          data: ["id": summary.popup?.ref ?? summary.id.uuidString, "url": url.absoluteString])))
    guard let before else { return output }
    return await notingOpenedPopups(output, on: summary, before: before)
  }

  func history(_ args: DewArguments, forward: Bool) async throws -> Output {
    let began = Date()
    try requireBrowser()
    let app = try app
    var t = try tab(args[option: "tab"] ?? args.positionals.first, popups: true)
    let waited = try await waitForPerson(t)
    if t.popup != nil { return try await popupHistory(args, t, forward: forward, waited: waited, began: began) }
    let state = try await browser(t, underErrorCard: true).state
    // Under Dew's error card, Back is the card's Go Back (`TabRuntime.canGoBack`/`goBack`): the engine's history, the page
    // an engine switch left, or, for a page opened from another, closing it for its opener.
    let card = forward ? nil : errorCard(on: t).flatMap { $0.isCertificate ? nil : $0 }
    let canGo = try card.map { _ in app.runtime.canGoBack(try browserTab(t)) } ?? (forward ? state.canGoForward : state.canGoBack)
    guard canGo else { throw Failure("there's nowhere to go \(forward ? "forward" : "back")") }
    let mark = try navigationMark(t)
    agentNavigates(t)
    let opener = forward ? nil : (try? browserTab(t))?.liveState.opener
    if forward { app.goForward(t.id) } else { app.goBack(t.id) }
    // A page opened from another, with no history of its own: Back closed it and fronted its opener. That's the page now,
    // the one waited on and named (the closed one has nothing to wait for).
    if let opener, app.library.tab(withID: t.id).map({ $0.liveState.pendingDeletion }) ?? true, var front = app.tab(opener.id) {
      if args.has("wait") || args.has("settled") { front = try await waitForLoad(front, timeout: timeout(args)) }
      let output = Output("went back to \(Self.clip(front.overriddenTitle ?? front.title)) (\(Self.shortID(front.id))): this page closed for it",
                          data: ["id": front.id.uuidString, "closed": t.id.uuidString])
      return Self.noting(waited: waited, try await settleAfter(args, front, began: began, output))
    }
    if args.has("wait") || args.has("settled") { t = try await waitForLoad(t, timeout: timeout(args), since: mark) }
    return Self.noting(waited: waited, try await settleAfter(args, t, began: began, Output(forward ? "went forward" : "went back", data: ["id": t.id.uuidString])))
  }

  func reload(_ args: DewArguments) async throws -> Output {
    let began = Date()
    try requireBrowser()
    var t = try tab(args[option: "tab"] ?? args.positionals.first, popups: true)
    let waited = try await waitForPerson(t)
    let mark = try navigationMark(t)
    agentNavigates(t)
    if t.popup != nil {
      try await browser(t, underErrorCard: true).reload(ignoringCache: args.has("hard"))
    } else if let card = errorCard(on: t), !card.isCertificate, !card.leaving {
      // Dew's error card: its Try Again (`TabRuntime.tryAgain`). On WebKit that loads the address that failed, not the
      // page left under the card, which a reload would.
      try app.runtime.tryAgain(browserTab(t))
    } else {
      try app.reload(t.id, ignoringCache: args.has("hard"), byPerson: false)
    }
    if args.has("wait") || args.has("settled") { t = try await waitForLoad(t, timeout: timeout(args), since: mark) }
    return Self.noting(waited: waited, try await settleAfter(args, t, began: began, Output("reloaded \(Self.clip(t.overriddenTitle ?? t.title))", data: ["id": t.id.uuidString])))
  }

  func close(_ args: DewArguments) async throws -> Output {
    try requireBrowser()
    let app = try app
    let refs = args.positionals.isEmpty ? [args[option: "tab"] ?? "active"] : args.positionals
    var waited: TimeInterval?
    // Resolved before any closes: numbers mean the list as it was. A pop-up or Peek closes as its card's ✕ does.
    let resolved = try refs.map { try tab($0, popups: true) }
    let popups = resolved.filter { $0.popup != nil }
    let asked = resolved.filter { $0.popup == nil }
    if !popups.isEmpty {
      for popup in popups {
        if let w = try await waitForPerson(popup) { waited = (waited ?? 0) + w }
        closePopup(popup)
      }
      if asked.isEmpty {
        return Self.noting(waited: waited, Output("closed \(popups.map { $0.popup?.ref ?? "" }.joined(separator: ", "))",
                                                  data: ["ids": popups.map { $0.popup?.ref ?? "" }]))
      }
    }
    // None closes under the person's hands: all wait for the pages they have, until none is theirs (one may become theirs
    // while another is waited for). One closed meanwhile is left out.
    while let paused = asked.first(where: { presence.isPaused($0.id) }) {
      do {
        if let w = try await waitForPerson(paused) { waited = (waited ?? 0) + w }
      } catch where presence.pageIsOpen?(paused.id) == false {
        continue  // closed while the person had it: left out below
      }
    }
    let gone = asked.filter { app.tab($0.id) == nil || app.library.tab(withID: $0.id)?.liveState.pendingDeletion == true }
    let targets = asked.filter { t in !gone.contains { $0.id == t.id } }
    // Each still its session's after the waits: the person may have moved one to another thread.
    for t in targets { try refuseOtherThreadsPage(t.id) }
    let before = app.undoChangeCount
    for t in targets {
      app.closeTab(t.id, source: .commandLine, stackUndo: app.undoChangeCount > before, userInitiated: true, canUndo: true)
    }
    return Self.noting(waited: waited, Output("done with \(targets.count) page\(targets.count == 1 ? "" : "s")"
                                                + (gone.isEmpty ? "" : " (\(gone.count) closed while the person had it)"),
                                              data: ["ids": targets.map(\.id.uuidString)]))
  }

  /// `back` and `forward` in a pop-up or Peek: its own browser's history.
  private func popupHistory(_ args: DewArguments, _ page: TabSummary, forward: Bool, waited: TimeInterval?, began: Date) async throws -> Output {
    var t = page
    let browser = try await browser(t, underErrorCard: true)
    guard forward ? browser.state.canGoForward : browser.state.canGoBack else { throw Failure("there's nowhere to go \(forward ? "forward" : "back")") }
    let mark = try navigationMark(t)
    AgentNavigations.mark(browser)
    if forward { browser.goForward() } else { browser.goBack() }
    if args.has("wait") || args.has("settled") { t = try await waitForLoad(t, timeout: timeout(args), since: mark) }
    let ref = page.popup?.ref ?? ""
    return Self.noting(waited: waited, try await settleAfter(args, t, began: began, Output(forward ? "went forward" : "went back", data: ["id": ref])))
  }

  /// Closes a pop-up or Peek as its card's ✕ does (`AppState.handlePopup`), wherever its card shows.
  func closePopup(_ page: TabSummary) {
    guard let app = try? app, let id = page.popup?.browser, let popup = app.runtime.agentPopup(id) else { return }
    if popup.isPeek {
      _ = app.effects.withdrawPopup(popup.handle)
      app.runtime.closePeek(popup.handle)
    } else {
      app.runtime.closePopup(popup.handle)
      _ = app.effects.withdrawPopup(popup.handle)
    }
  }

  // MARK: Commands

  func listCommands(_ args: DewArguments) throws -> Output {
    let env = try env
    let query = args.rest(from: 0)?.lowercased()
    var rows: [[String]] = []
    var data: [[String: Any]] = []
    var listed = Set<CommandID>()
    for command in env.paletteCommands() {
      listed.insert(command.id)
      let row = command.row
      guard query.map({ row.searchText.contains($0) || command.id.rawValue.lowercased().contains($0) }) ?? true else { continue }
      let keys = env.shortcuts.displayShortcut(for: command.id)?.dewDescription ?? row.fixedShortcut.map(env.shortcuts.keycap)?.dewDescription ?? ""
      let note = command.id.rawValue.hasPrefix("doc.") ? "(how-to)" : row.disabled ? "unavailable now" : ""
      rows.append([command.id.rawValue, Self.clip(row.title, 50), keys, note])
      data.append(["id": command.id.rawValue, "title": row.title, "subtitle": orNull(row.subtitle), "shortcut": keys,
                   "category": "\(row.category)", "disabled": row.disabled])
    }
    if args.has("all") {
      for id in env.registry.ids where !listed.contains(id) {
        guard query.map({ id.rawValue.lowercased().contains($0) }) ?? true else { continue }
        let keys = env.shortcuts.displayShortcut(for: id)?.dewDescription ?? ""
        rows.append([id.rawValue, "(shortcut only)", keys, ""])
        data.append(["id": id.rawValue, "title": NSNull(), "shortcut": keys, "shortcutOnly": true])
      }
    }
    return Output(rows.isEmpty ? "no commands match" : Self.table(rows), data: data)
  }

  /// A command by id, else by title (exactly, then the only one containing it).
  func command(_ text: String) throws -> CommandID {
    let env = try env
    // Not Go to favorite past "Favorite rows" (`showsCommand`): it's not one of Dew's until the rows come back.
    if env.registry[CommandID(text)] != nil, env.showsCommand(CommandID(text)) { return CommandID(text) }
    let lower = text.lowercased()
    if let id = env.registry.ids.first(where: { $0.rawValue.lowercased() == lower && env.showsCommand($0) }) { return id }
    let rows = env.paletteCommands().filter { !$0.id.rawValue.hasPrefix("doc.") }
    if let exact = rows.first(where: { $0.row.title.lowercased() == lower }) { return exact.id }
    let rowIDs = Set(env.registry.rowOrder)
    if let exact = env.shortcutSettingsCommands().first(where: {
      !rowIDs.contains($0.id) && !$0.id.rawValue.hasPrefix(UserCommands.prefix) && $0.row.title.lowercased() == lower
    }) { return exact.id }
    // Every word of it in the title (or the command bar's keywords), enabled rows first.
    let words = lower.split(separator: " ").map(String.init)
    let partial = rows.filter { row in words.allSatisfy { row.row.searchText.contains($0) || row.id.rawValue.lowercased().contains($0) } }
    let enabled = partial.filter { !$0.row.disabled }
    if enabled.count == 1 { return enabled[0].id }
    if enabled.isEmpty, partial.count == 1 { return partial[0].id }
    if partial.isEmpty { throw Failure("no command \"\(text)\" (dew commands \(words.first ?? "") lists some)") }
    let names = (enabled.isEmpty ? partial : enabled).prefix(8).map { "  \($0.id.rawValue)  \($0.row.title)" }.joined(separator: "\n")
    throw Failure("\"\(text)\" matches \(partial.count) commands; use one's id:\n\(names)")
  }

  /// The command `text` names (an id or a title), if it may run now: what `dew run` and AppleScript's `run command`
  /// check before running one.
  /// `targeted`: run on a named page or workspace (`--tab`, `--workspace`), so whether the row is disabled (which reads the
  /// page in front) isn't the question.
  func runnableCommand(_ text: String, targeted: Bool = false) throws -> CommandID {
    let env = try env
    try requireBrowser()
    let id = try command(text)
    // The person's whatever its state, so the refusal doesn't hang on whether it could run now.
    try refuseForAgent(id, title: env.row(id)?.title ?? id.rawValue)
    if !targeted, let row = env.row(id), row.disabled { throw Failure("\(row.title) can't run right now") }
    try refuseIfAIOff(id)
    return id
  }

  /// The commands `run --tab` / `--workspace` take: those that read their page or workspace from the invocation
  /// (`CommandInvocation.target`), checked one by one (`DewAgentAppTiers`, and its test). Others act on what's in front.
  static func takesTarget(_ id: CommandID) -> Bool {
    guard let command = DewAgentAppTiers.command(id) else { return false }
    return command.scope != .window
  }

  /// The window showing a workspace, if one does: a command on a named page runs in that window's context.
  func window(showing workspaceID: UUID?) -> AppState? {
    guard let workspaceID else { return nil }
    return delegate?.services?.windows.open.first { !$0.isClosed && $0.currentWorkspace?.id == workspaceID }
  }

  func runCommand(_ args: DewArguments) async throws -> Output {
    let env = try env
    guard let text = args.rest(from: 0) else { throw Failure("usage: dew run <command id or title> [--tab <page> | --workspace <ws>]", code: 2) }
    let pageRef = args[option: "tab"], workspaceRef = args[option: "workspace"]
    let targeted = pageRef != nil || workspaceRef != nil
    let id = try runnableCommand(text, targeted: targeted)
    var target: CommandInvocationTarget?
    var targetWorkspace: UUID?
    var targetPage: TabSummary?
    if targeted {
      guard Self.takesTarget(id) else {
        throw Failure("\(env.row(id)?.title ?? id.rawValue) acts on what's in front: run it without --tab or --workspace", code: 2)
      }
      if let pageRef {
        let page = try tab(pageRef)
        target = .page(page.id); targetWorkspace = page.workspaceID; targetPage = page
      } else if let workspaceRef {
        let w = try workspace(workspaceRef, partialTitles: false)
        target = .workspace(w.id); targetWorkspace = w.id
      }
    }
    // Many act on the page in front (reload, close, back): not while the person has it. A named page waits for itself,
    // as `close` does.
    let waited: TimeInterval?
    if let targetPage { waited = try await waitForPerson(targetPage) } else { waited = try await waitForPersonOnPageInFront() }
    let before = try overlayDescriptions(app)
    // Titles change with the state ("Open side page" / "Close side page"): the one that was picked.
    let title = env.row(id)?.title ?? id.rawValue
    if let target { env.run(id, target: target, in: window(showing: targetWorkspace)) } else { env.run(id, source: .agent) }
    // A command that opens something (the command bar, Rename, Settings) shows it a beat later.
    try? await Task.sleep(for: .milliseconds(120))
    let opened = try overlayDescriptions(app).filter { !before.contains($0) }
    return Self.noting(waited: waited, Output("ran \(title)" + (opened.isEmpty ? "" : "; now open: \(opened.joined(separator: ", "))"),
                                              data: ["command": id.rawValue, "opened": opened]))
  }

  func press(_ args: DewArguments) async throws -> Output {
    let env = try env
    guard let text = args.rest(from: 0), let shortcut = DewKeys.parse(text) else { throw Failure("usage: dew press <keys> (cmd+t, shift+cmd+n, D)", code: 2) }
    try requireBrowser()
    try requireNoAgentQuestion()
    // Not while another device's key request is up: its answer is the person's.
    try requireNoKeyRequest()
    // Dew's shortcuts often act on the page in front (⌘R, ⌘W, ⌘[), and keys Dew doesn't use go to it: not while the
    // person has it. What's in front and what the keys mean are read after.
    let waited = try await waitForPersonOnPageInFront()
    let state = env.guaranteedMappingState(env.focusSnapshot)
    let mapping = env.shortcuts.mapping(for: state)
    let matches = mapping.pairs.filter { $0.shortcut.key == shortcut.key && $0.shortcut.modifiers.intersection(.flagsThatMatter) == shortcut.modifiers }
    if let match = matches.first(where: { env.registry[$0.id] != nil }) ?? matches.first {
      try refuseForAgent(match.id, title: env.row(match.id)?.title ?? match.id.rawValue)
      try refuseIfAIOff(match.id)
      let before = try overlayDescriptions(app)
      let title = env.row(match.id)?.title ?? match.id.rawValue
      env.run(match.id, keyboardShortcut: true, eventCharacters: String(shortcut.key.character), source: .agent)
      try? await Task.sleep(for: .milliseconds(120))
      let opened = try overlayDescriptions(app).filter { !before.contains($0) }
      return Self.noting(waited: waited, Output("\(shortcut.glyphDescription): \(title)" + (opened.isEmpty ? "" : "; now open: \(opened.joined(separator: ", "))"),
                                                data: ["keys": shortcut.dewDescription, "command": match.id.rawValue, "opened": opened]))
    }
    // Not one of Dew's: the page gets it, as it would from the keyboard.
    let sent = try await key(args)
    return Self.noting(waited: waited, Output("\(shortcut.glyphDescription) isn't a Dew shortcut; \(sent.text)", data: sent.data))
  }

  // MARK: Settings

  func settings(_ args: DewArguments) throws -> Output {
    let env = try env
    let verb = args.positionals.first?.lowercased()
    switch verb {
    case "get":
      guard let key = args.positionals.dropFirst().first else { throw Failure("usage: dew settings get <key>", code: 2) }
      guard let setting = DewSettings.setting(key) else { throw Failure(DewSettingError.unknownKey(key).description) }
      // A switch this copy doesn't have (`DewSettings.isHidden`) reads as it refuses a change.
      if DewSettings.isHidden(setting.key, env: env), let reason = DewSettings.unavailableReason(setting.key, env: env) {
        throw Failure(DewSettingError.unavailable(key: setting.key, reason: reason).description, code: 2)
      }
      if let list = setting.list {
        // One item's value, or every item on a line of its own.
        if let name = args.positionals.dropFirst(2).first {
          var value = try listing { try DewSettings.item(setting.key, name, env: env) }
          // Dew's own (site-search-built-in): any of them, on ("") unless it's turned off.
          if let on = list.noValue, value.isEmpty {
            _ = try listing { try list.check(name, "") }
            value = on
          }
          guard !value.isEmpty else { throw Failure("no \(list.one) \"\(name)\" of yours in \(setting.key)") }
          return Output(value, data: ["key": setting.key, "item": name, "value": value])
        }
        let items = list.items(env)
        return Output(items.isEmpty ? list.noValue.map { "all \($0)" } ?? "no \(list.many) of yours" : Self.table(items.map { [$0.name, $0.value] }).trimmingCharacters(in: .newlines),
                      data: ["key": setting.key, "items": items.map { ["item": $0.name, "value": $0.value] }])
      }
      let value = setting.get(env)
      return Output(Self.displayValue(value, setting.kind), data: ["key": setting.key, "value": value])
    case "set", "remove":
      let rest = Array(args.positionals.dropFirst())
      // Let agents control Dew and Full access are changed in Dew alone, whoever runs `dew`.
      if let why = OutsideAgentAccess.settingRefusal(DewSettings.setting(rest.first ?? "")?.key ?? rest.first ?? "") { throw Failure(why) }
      if let setting = DewSettings.setting(rest.first ?? ""), let list = setting.list {
        // A list's item, through its Settings page's path (`DewSettings.setItem`); removing sets it to nothing.
        let removing = verb == "remove"
        guard rest.count >= (removing ? 2 : 3) else {
          throw Failure(removing ? "usage: dew settings remove \(setting.key) <\(list.one)>" : "usage: dew settings set \(setting.key) <\(list.one)> <value>", code: 2)
        }
        let had = try listing { try DewSettings.item(setting.key, rest[1], env: env) }
        // Removing one of Dew's own from the turned-off list turns it back on, already on or not.
        if removing, had.isEmpty, list.noValue == nil { throw Failure("no \(list.one) \"\(rest[1])\" of yours in \(setting.key)") }
        let value = try listing { try DewSettings.setItem(setting.key, rest[1], to: removing ? "" : rest.dropFirst(2).joined(separator: " "), env: env) }
        let shown = value.isEmpty ? list.noValue ?? value : value
        return Output(removing && list.noValue == nil ? "removed \(rest[1]) from \(setting.key)" : "\(setting.key) \(rest[1]) = \(shown)",
                      data: ["key": setting.key, "item": rest[1], "value": value])
      }
      guard verb == "set" else { throw Failure("dew settings remove takes a list setting (site-search) and its item", code: 2) }
      guard rest.count >= 2 else { throw Failure("usage: dew settings set <key> <value>", code: 2) }
      do {
        var given = rest.dropFirst().joined(separator: " ")
        // A folder means what it means in the shell (the app's own working directory is /).
        if DewSettings.setting(rest[0])?.key == "downloads-folder", given != "ask" { given = path(given).path }
        // Favorite rows go up one row at a time (`DewSettings.favoriteRowsStepRefusal`), down any number at once.
        if DewSettings.setting(rest[0])?.key == "favorite-rows", let to = Int(try DewSettings.check("favorite-rows", given).1),
           let why = DewSettings.favoriteRowsStepRefusal(now: env.context.favoriteRows, to: to) {
          throw Failure(why, code: 2)
        }
        let value = try DewSettings.set(rest[0], to: given, env: env)
        let kind = DewSettings.setting(rest[0])?.kind ?? .text
        return Output("\(rest[0]) = \(Self.displayValue(value, kind))", data: ["key": rest[0], "value": value])
      } catch let error as DewSettingError {
        throw Failure(error.description, code: 2)
      }
    case "open":
      env.modals.present(.accountPreferences(Self.preferencesCategory(args.positionals.dropFirst().first)))
      return Output("opened Settings")
    default:
      let query = args.rest(from: 0)?.lowercased()
      var rows: [[String]] = []
      var data: [[String: Any]] = []
      var section = ""
      // Not the switches this copy doesn't have (`DewSettings.isHidden`), as Settings and Lazy Search leave them out.
      for setting in DewSettings.all where !DewSettings.isHidden(setting.key, env: env) {
        guard query.map({ setting.key.contains($0) || setting.title.lowercased().contains($0) || setting.section.lowercased() == $0 }) ?? true else { continue }
        if setting.section != section, query == nil { section = setting.section; rows.append(["", "", ""]); rows.append([section.uppercased(), "", ""]) }
        let value = setting.get(env)
        let kind: String
        switch setting.kind {
        case .bool: kind = "on|off"
        case .choice(let choices): kind = choices.joined(separator: "|")
        case .text: kind = "text"
        case .list: kind = "list"
        }
        let shown = value.isEmpty ? setting.list?.noValue.map { "all \($0)" } : nil
        rows.append([setting.key, Self.clip(shown ?? Self.displayValue(value, setting.kind), 40), setting.title])
        data.append(["key": setting.key, "value": value, "section": setting.section, "title": setting.title, "values": kind])
      }
      return Output(Self.table(rows).trimmingCharacters(in: .newlines), data: data)
    }
  }

  static func displayValue(_ value: String, _ kind: DewSetting.Kind) -> String {
    if kind == .list { return value.isEmpty ? "none of yours" : value }
    return kind == .bool ? (value == "true" ? "on" : "off") : value
  }

  /// A list setting's call, its errors as `set`'s are (code 2).
  private func listing<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch let error as DewSettingError { throw Failure(error.description, code: 2) }
  }

  static func preferencesCategory(_ name: String?) -> PreferencesCategory {
    let wanted = name?.lowercased().replacingOccurrences(of: "-", with: " ") ?? ""
    return PreferencesCategory.allCases.first { $0.name.lowercased() == wanted || $0.name.lowercased().hasPrefix(wanted) && !wanted.isEmpty }
      ?? .general
  }

  // MARK: Shortcuts

  func shortcuts(_ args: DewArguments) throws -> Output {
    let env = try env
    let verb = args.positionals.first?.lowercased()
    let rest = Array(args.positionals.dropFirst())
    func keys(_ texts: [String]) throws -> [Shortcut] {
      try texts.map { text in
        guard let shortcut = DewKeys.parse(text) else { throw Failure("\"\(text)\" isn't a key combination (cmd+shift+k, opt+up, D)", code: 2) }
        return shortcut
      }
    }
    switch verb {
    case "set", "add", "remove":
      guard rest.count >= 2 else { throw Failure("usage: dew shortcuts \(verb!) <command> <keys>", code: 2) }
      let id = try command(rest[0])
      guard env.registry.remappableOrder.contains(id), env.row(id)?.fixedShortcut == nil else {
        throw Failure("\(id.rawValue)'s shortcut is fixed (Settings › Shortcuts can't change it either)")
      }
      let given = try keys(Array(rest.dropFirst()))
      // Keys a command could never run on (⌘Q: `ShortcutStore.refusal`), or Search from anywhere can't take from other
      // apps, as Settings › Shortcuts refuses them. Removing them (one saved before) still works.
      if verb != "remove", let refusal = given.lazy.compactMap({ env.shortcuts.refusal($0, for: id) }).first {
        throw Failure("\(refusal) Settings › Shortcuts refuses those keys too.")
      }
      var current = env.shortcuts.shortcuts(for: id)
      switch verb {
      case "set": current = given
      case "add": current += given.filter { !current.contains($0) }
      default: current.removeAll { given.contains($0) }
      }
      env.shortcuts.setShortcuts(current, for: id)
      let shown = env.shortcuts.shortcuts(for: id).map(\.dewDescription)
      let conflicts = env.shortcuts.conflictingCommandIDs.contains(id) ? " (another command has the same keys: dew shortcuts \(given.first?.dewDescription ?? ""))" : ""
      return Output("\(id.rawValue): \(shown.isEmpty ? "none" : shown.joined(separator: ", "))\(conflicts)",
                    data: ["command": id.rawValue, "shortcuts": shown])
    case "like":
      // Another browser's keys (`ShortcutPreset`), as Dew Agent's card sets them: its style, then each key, taken from any
      // command that had it. --dry-run says what would change.
      guard let name = args.rest(from: 1), !name.isEmpty else { throw Failure("usage: dew shortcuts like <browser> [--dry-run]", code: 2) }
      guard let table = BrowserShortcutTable.named(name) else {
        throw Failure("Dew doesn't know \(name)'s shortcuts. It knows: \(BrowserShortcutTable.knownNames.joined(separator: ", ")).", code: 2)
      }
      let plan = ShortcutPreset.plan(table, env: env)
      let dry = args.has("dry-run")
      if !dry, !plan.isEmpty { ShortcutPreset.apply(plan, env: env) }
      let data: [String: Any] = [
        "browser": table.id, "applied": !dry && !plan.isEmpty, "style": plan.styleAfter.mode.name,
        "keys": plan.keys.map { ["keys": $0.keys, "command": $0.command, "from": $0.from as Any] },
        "yours": plan.yours, "refused": plan.refused,
      ]
      return Output(plan.text(applied: !dry && !plan.isEmpty), data: data)
    case "reset":
      if args.has("all") {
        env.shortcuts.resetAll()
        return Output("every shortcut is back to Dew's own")
      }
      guard let name = rest.first else { throw Failure("usage: dew shortcuts reset <command> | --all", code: 2) }
      let id = try command(name)
      env.shortcuts.resetToDefault(id)
      let shown = env.shortcuts.shortcuts(for: id).map(\.dewDescription)
      return Output("\(id.rawValue): \(shown.isEmpty ? "none" : shown.joined(separator: ", "))", data: ["command": id.rawValue, "shortcuts": shown])
    default:
      let query = args.rest(from: 0)
      let parsed = query.flatMap(DewKeys.parse)
      var rows: [[String]] = []
      var data: [[String: Any]] = []
      for id in env.registry.remappableOrder + env.registry.ids.filter({ !env.registry.remappableOrder.contains($0) })
        where env.showsCommand(id) {
        let shortcuts = env.shortcuts.shortcuts(for: id)
        let title = env.commandTitle(for: id) ?? ""
        if let query {
          let lower = query.lowercased()
          let byKeys = parsed.map { p in shortcuts.contains { $0.key == p.key && $0.modifiers == p.modifiers } } ?? false
          guard byKeys || id.rawValue.lowercased().contains(lower) || title.lowercased().contains(lower) else { continue }
        } else if shortcuts.isEmpty {
          continue
        }
        let custom = !env.shortcuts.isDefault(id)
        rows.append([id.rawValue, shortcuts.map(\.dewDescription).joined(separator: ", "), Self.clip(title, 44), custom ? "changed" : ""])
        data.append(["command": id.rawValue, "title": title, "shortcuts": shortcuts.map(\.dewDescription), "changed": custom])
      }
      let header = "mapping: \(env.settings.settings.shortcutMappingMode.name) (dew settings set shortcut-mapping …)\n"
      return Output(rows.isEmpty ? "no shortcuts match" : header + Self.table(rows), data: data)
    }
  }

  // MARK: History

  func historyList(_ args: DewArguments) throws -> Output {
    let app = try app
    var limit = 30
    if let text = args[option: "limit"] {
      guard let given = Int(text), given > 0 else { throw Failure("--limit needs a positive number", code: 2) }
      limit = given
    }
    let query = args.rest(from: 0)?.lowercased()
    let entries = app.historyEntries().filter { entry in
      query.map { entry.displayTitle.lowercased().contains($0) || entry.url.absoluteString.lowercased().contains($0) } ?? true
    }.prefix(limit)
    let rows = entries.map { [Self.clip($0.displayTitle, 50), Self.clip($0.url.absoluteString, 70)] }
    let data = entries.map { ["title": $0.displayTitle, "url": $0.url.absoluteString] }
    return Output(rows.isEmpty ? "nothing in history matches" : Self.table(rows), data: Array(data))
  }

  // MARK: Questions over the page

  func dialog(_ args: DewArguments) async throws -> Output {
    let app = try app
    // Every window's (an agent session's own), and a mini-window's page asks in the mini-window. `--tab`: that page's;
    // without it, in a session, only the session's own (`questionsInReach`).
    let page = try args[option: "tab"].map { try tab($0) }
    let open = page == nil ? questionsInReach(app, openQuestions(app)) : openQuestions(app)
    let verb = args.positionals.first?.lowercased()
    let held = app.services.needsYou.held
    // A held question is in no window: never "on top" (an accept mustn't find it by being first).
    @MainActor func inCorner(_ question: OpenQuestion) -> Bool {
      question.presenter !== held && question.presenter.current == nil && question.presenter.isInCorner(question.modal)
    }
    // One a bare `dew dialog ask` can put to the person now: a site's permission, camera or microphone (not a device
    // chooser or a file question, `askAboutPrompt`), its page known, its request watched, no banner already over that page.
    @MainActor func askable(_ question: OpenQuestion) -> Bool {
      Self.canPutToPerson(question.modal) && question.modal.watchedPrompt != nil
        && question.tabID.map { presence.question(on: $0) == nil } == true
    }
    // On top, window by window, front first: its centered card, else its newest corner card
    // (for a bare `dew dialog ask`, its newest one that can be put to the person). Else, for an ask, the newest corner
    // card anywhere, which says why it can't.
    let onTop: OpenQuestion? = {
      var windows: [ModalPresenter] = []
      for question in open where question.presenter !== held && !windows.contains(where: { $0 === question.presenter }) {
        windows.append(question.presenter)
      }
      for presenter in windows {
        let mine = open.filter { $0.presenter === presenter }
        if let centered = mine.first(where: { $0.presenter.current?.id == $0.modal.id }) { return centered }
        if let corner = mine.first(where: { inCorner($0) && (verb != "ask" || askable($0)) }) { return corner }
      }
      return verb == "ask" ? open.first(where: inCorner) : nil
    }()
    // One under another (a session page's, below a question of the person's) is only listed or turned down: an accept
    // mustn't answer a confirm nobody can see.
    let buried = verb == nil || DewPermissionPrompts.ruling(for: verb) == .deny ? open.first : nil
    guard let asked = page.map({ page in open.first { $0.tabID == page.id } }) ?? onTop ?? buried else {
      // No card asking: a certificate warning is the page's question (`answerCertificateWarning`).
      let warnings = certificateWarnings(app, page: page)
      if let warning = warnings.first {
        return try await answerCertificateWarning(warning, verb: verb, others: warnings.count - 1, app)
      }
      return Output(page == nil ? "nothing is asking" : "nothing is asking on that page", data: ["question": NSNull(), "questions": [Any]()])
    }
    let asker = asked.tabID.map(Self.shortID)
    let top = asked.modal
    var modals = asked.presenter
    let name = Self.questionName(top)
    /// After a wait (the person's page, the agent's access): that question, by id, where it is now (its page went to or
    /// from a mini-window meanwhile). Gone, or held for the person in a needs-you card: nothing is answered.
    @MainActor func current() throws -> ModalPresenter {
      guard let owner = questionOwner(top.id, app) else { throw Failure("it isn't asking any more: \(name)") }
      guard owner !== held else {
        throw Failure("\(name) went to the person in a needs-you card meanwhile: only they answer it there",
                      code: DewPermissionPrompts.personOnlyCode)
      }
      return owner
    }
    // Held for the person in a needs-you card: listed, and turned down only as Dew's own uncounted no.
    if verb != nil, modals === held {
      guard ["dismiss", "deny", "cancel", "no"].contains(verb ?? "") else {
        throw Failure("\(name) is held for the person in a needs-you card (a running job's page nobody can see): only they answer "
                      + "it there; dew dialog dismiss turns it down", code: DewPermissionPrompts.personOnlyCode)
      }
      try await requireAgentAccess(toQuestion: top, in: modals)
      // That one, by id, where it is now (it may have moved into its page's window meanwhile).
      guard modals.owns(top.id) else { throw Failure("it isn't held any more: \(name)") }
      app.services.needsYou.dismissFromCommandLine(top)
      return Output("dismissed: \(name)")
    }
    if verb != nil, top.isAgentQuestion { throw agentQuestionIsOpen() }
    if verb != nil, case .setupPreview = top { throw setupPreviewIsOpen() }
    // Put to the person (`dialog ask`, `ask-human`): theirs to answer.
    if verb != nil, let tabID = asked.tabID, let open = presence.question(on: tabID) {
      throw Failure("the person has this page: \(open.label) asked them \"\(Self.clip(open.message, 40))\" and the answer isn't in yet",
                    code: AgentExit.asking)
    }
    // A page's permission: turned down or put to the person, never allowed from here (`DewPermissionPrompts`).
    if let wants = top.promptWants {
      switch DewPermissionPrompts.ruling(for: verb, button: args.rest(from: 1)) {
      case .personOnly:
        if case .passkey = top {
          throw Failure("a passkey is the person's: they go on in Dew with their phone or security key (dew dialog dismiss cancels it)",
                        code: DewPermissionPrompts.personOnlyCode)
        }
        if case .fillAsk = top {
          throw Failure("a fill is the person's: they answer it in Dew with Touch ID (dew dialog dismiss cancels it)",
                        code: DewPermissionPrompts.personOnlyCode)
        }
        throw Failure(DewPermissionPrompts.personOnlyMessage(wants: wants, tab: asker), code: DewPermissionPrompts.personOnlyCode)
      case .ask: return try await askAboutPrompt(asked, wants: wants, args)
      case .deny where verb == "button":
        // Its own Don't allow / Not now: turned down, as `deny` does.
        try await requireAgentAccess(toQuestion: top, in: modals)
        modals = try current()
        modals.remove(id: top.id)
        ModalPresenter.answerDefault(top)
        return Output("dismissed: \(name)")
      case .show, .deny, .unknown: break
      }
    } else if verb == "ask" {
      throw Failure("dew dialog ask is for a page's permission question (\(name)); dew ask-human asks the person anything")
    }
    try refuseAnswerForAgent(verb, top)
    // Answering a page's question acts on the page: it waits for a page the person has, and then the question may be
    // theirs to have answered.
    if verb != nil, let asker = modals.asker(of: top), let summary = app.tab(asker), try await waitForPerson(summary) != nil,
       questionOwner(top.id, app) == nil {
      throw Failure("the person answered it while they had the page: \(name)")
    }
    switch verb {
    case nil:
      var data: [String: Any] = ["question": name, "count": open.count, "questions": open.map(questionData)]
      if top.isPermissionPrompt { data["permission"] = questionData(asked) }
      let others = open.filter { $0.modal.id != top.id }.map { "also: \(Self.questionName($0.modal))\($0.tabID.map { " (page \(Self.shortID($0))" + ")" } ?? "")" }
      let advice = top.isPermissionPrompt ? "\n" + DewPermissionPrompts.note(wants: top.promptWants ?? "", tab: asker) : ""
      return Output(([name + advice] + others).joined(separator: "\n"), data: data)
    case "accept", "allow", "ok", "yes":
      if case .confirmation(let request) = top, request.personOnly { throw Self.personOnlyConfirmation(name) }
      try await requireAgentAccess(toQuestion: top, in: modals)
      modals = try current()
      modals.remove(id: top.id)
      switch top {
      case .jsDialog(let request, _): request.respond(accept: true, text: args.rest(from: 1) ?? request.defaultPrompt)
      case .externalProtocol(let request): request.respond(open: true, remember: false)
      case .confirmation(let request):
        guard let main = request.buttons.first(where: { $0.style == .main }) ?? request.buttons.first else { break }
        main.action()
      // A permission (a device chooser and a file question included) never gets here (`personOnly`).
      case .permission, .mediaCapture, .deviceChooser, .fileAccess, .passkey, .fillAsk, .httpAuth, .popup, .whatsNew, .agentPermission,
           .agentSwitch, .agentFiles, .setupPreview:
        modals.present(top, for: asked.tabID)
        throw Failure("answer this one in the app (or dew dialog dismiss)")
      }
      return Output("accepted: \(name)")
    case "dismiss", "deny", "cancel", "no":
      try await requireAgentAccess(toQuestion: top, in: modals)
      // That one, by id: after the wait something else may be on top (another agent's question).
      modals = try current()
      modals.remove(id: top.id)
      // A permission is turned down for this time (Chrome's dismiss): nothing is kept for the site.
      ModalPresenter.answerDefault(top)
      return Output("dismissed: \(name)")
    case "button":
      guard case .confirmation(let request) = top, let title = args.rest(from: 1) else { throw Failure("usage: dew dialog button <title> (for a confirmation)", code: 2) }
      try await requireAgentAccess(toQuestion: top, in: modals)
      guard let button = request.buttons.first(where: { $0.title.lowercased() == title.lowercased() }) else {
        throw Failure("its buttons are \(request.buttons.map(\.title).joined(separator: ", "))")
      }
      if request.personOnly, button.style != .cancel { throw Self.personOnlyConfirmation(name) }
      modals = try current()
      modals.remove(id: top.id)
      button.action()
      return Output("pressed \(button.title)")
    default:
      throw Failure("usage: \(Self.dialogUsage)", code: 2)
    }
  }

  /// Where question `id` is now, by id (a window, a mini-window, or held for the person): it moves with its page.
  func questionOwner(_ id: String, _ app: AppState) -> ModalPresenter? {
    questionPresenters(app).first { $0.owns(id) }
  }

  /// `dew dialog ask` can put this question to the person: a site's permission, camera or microphone (`askAboutPrompt`).
  static func canPutToPerson(_ modal: ModalPresenter.Modal) -> Bool {
    switch modal {
    case .permission, .mediaCapture: return true
    default: return false
    }
  }

  func modal(_ args: DewArguments) throws -> Output {
    let env = try env
    if args.positionals.first?.lowercased() == "close" {
      guard let modal = env.modals.modal else { return Output("nothing is open") }
      let name = Self.modalName(modal, shown: env.modals.shownPreferencesCategory)
      env.modals.dismiss()
      return Output("closed \(name)")
    }
    let items = try overlayDescriptions(app)
    return Output(items.isEmpty ? "nothing is open" : items.joined(separator: "\n"), data: ["open": items])
  }
}

extension DewCommands {
  /// A confirmation only the person says yes to (`ConfirmationRequest.personOnly`): turned down from here, never accepted.
  static func personOnlyConfirmation(_ name: String) -> Failure {
    Failure("only the person can say yes to this (\(name)), in Dew: ask them to; dew dialog dismiss turns it down",
            code: DewPermissionPrompts.personOnlyCode)
  }
}
