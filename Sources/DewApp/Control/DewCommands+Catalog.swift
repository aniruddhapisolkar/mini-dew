import AppKit
import DewCore

/// What agents learn about `dew` from the app itself: the catalog `dew mcp` makes its tools from, and
/// the skill `dew skill install` writes. Both come from `commands`, so a command added there reaches them as it is.
extension DewCommands {
  /// Not offered to agents as MCP tools, and refused to a call through `dew mcp`: `help`, `catalog` and `skill` describe
  /// the tools themselves (and `skill` writes into the person's agent settings); `quit` and `focus` take the browser or the
  /// screen from the person; `connect`, `disconnect` and `reply` are for an agent's own shell.
  static let notAgentTools: Set<String> = ["help", "catalog", "skill", "connect", "disconnect", "quit", "focus", "reply"]

  /// Set for the whole of a request that came through `dew mcp`, so what runs other commands (`run`, `press`, a batch's
  /// steps) is held to the same.
  @TaskLocal static var forAgentTool = false

  /// Full access (Settings › AI) is on: an agent may do what `OutsideAgentAccess.Held` holds.
  var agentsFullAccess: Bool { delegate?.services?.preferences.agentsFullAccess ?? false }

  /// Refuses `held` to an agent (`fromAgent`) while Full access is off (`OutsideAgentAccess`).
  func refuseHeld(_ held: OutsideAgentAccess.Held) throws {
    if let why = OutsideAgentAccess.refusal(held, fromAgent: Self.fromAgent, fullAccess: agentsFullAccess) { throw Failure(why) }
  }

  /// What an agent may not do (`fromAgent`): through `dew mcp` (`DewRequest.agentToolClient`), and in a shell under a
  /// known agent's own process (Claude Code's, say: `AgentIdentity.isAgentsOwnProcess`). What an agent could do anyway by
  /// going around Dew is open to it; only `OutsideAgentAccess.Held` waits for Full access. Held here, in the app, and not
  /// only by the tool: the tool's own check sees the first word, and a `run`, a `press` or a batch's step would get past
  /// it. A shell an app started (the person's terminal, an editor's) isn't held to it: there a person and an agent look
  /// the same.
  func refuseForAgent(_ name: String, _ args: DewArguments) throws {
    if Self.forAgentTool, Self.notAgentTools.contains(name) { throw Failure("an agent can't use dew \(name) through dew mcp; ask the person") }
    if name == "settings", let verb = args.positionals.first?.lowercased(), ["set", "remove"].contains(verb) { try refuseHeld(.settings) }
    // The rest is `dew mcp`'s alone: an agent's shell reads the clipboard and writes files anyway.
    guard Self.forAgentTool else { return }
    // Pasting reads the person's clipboard into the page (`press` sends keys Dew doesn't use to the page too).
    if name == "key" || name == "press", let text = args.rest(from: 0),
       text.split(separator: " ").compactMap({ DewKeys.parse(String($0)) }).contains(where: DewAgentPolicy.isPaste) {
      throw Failure("an agent can't paste the person's clipboard into a page: type the text instead")
    }
    // Pictures from an agent go to Dew's own folder, and other output comes back in the call: a path could be any file
    // of the person's.
    if name == "screenshot", !args.positionals.isEmpty || args[option: "output"] != nil {
      throw Failure("through dew mcp a screenshot goes to Dew's own folder: leave out the file")
    }
    if args[option: "output"] != nil { throw Failure("through dew mcp the output comes back in the answer: leave out -o") }
  }

  /// A command of an AI feature Settings › AI has off (Ask Dew, Summarize…) isn't run: it would only show the person a
  /// toast, and `dew` would say it ran. Exit 16, for the person's `dew` and an agent's alike.
  func refuseIfAIOff(_ id: CommandID) throws {
    guard let ai = try env.backend?.ai else { return }
    for feature in AIFeature.features(of: id) {
      if let refusal = ai.refusal(feature) { throw Failure(refusal.errorDescription ?? "AI is off in Settings › AI.", code: 16) }
    }
  }

  /// `run` and `press` from an agent (`fromAgent`): the person's account, passwords and clipboard are refused whatever
  /// Full access says (`DewAgentPolicy.refusedToOutsideAgents`); a command that changes a setting waits for Full access
  /// (`OutsideAgentAccess.isSettingCommand`).
  func refuseForAgent(_ id: CommandID, title: String) throws {
    if Self.fromAgent, DewAgentPolicy.isRefusedToOutsideAgents(id) {
      throw Failure("only the person can run \(title) (\(id.rawValue)): ask them to, in Dew")
    }
    guard OutsideAgentAccess.isSettingCommand(id) else { return }
    try refuseHeld(.settings)
  }

  /// The same rules for a command an outside agent's input reaches any other way: the command bar's Return, a shortcut
  /// (`dew ui key`), a menu pick or a button (`CommandEnvironment.agentRefusal`, while `AgentInput.outsideAgentActive`).
  static func installAgentCommandGate(fullAccess: @escaping @MainActor () -> Bool) {
    CommandEnvironment.agentRefusal = { id in
      AgentInput.outsideAgentActive ? OutsideAgentAccess.commandRefusal(id, fullAccess: fullAccess()) : nil
    }
  }

  /// `dialog` from an agent (`fromAgent`): it answers a page's own alert, confirm or prompt, and can turn down anything; what
  /// grants something (the camera or microphone, a site permission, past a certificate error, another app) or answers
  /// Dew's own question waits for Full access (`OutsideAgentAccess.Held.permissionAnswer`): Dew's own confirmations and a
  /// page's request to open another app. A page's camera, microphone or site permission is never allowed from here, by
  /// anyone (`DewPermissionPrompts`, checked before this).
  func refuseAnswerForAgent(_ verb: String?, _ question: ModalPresenter.Modal) throws {
    guard let verb, ["accept", "allow", "ok", "yes", "button"].contains(verb) else { return }
    if case .jsDialog = question { return }
    // Another app's link: never opened through `dew mcp`, Full access or not (`OtherAppLinks`).
    if case .externalProtocol = question, Self.outsideAgentTool {
      throw Failure("through dew mcp an agent can't open another app (\(Self.questionName(question))); dew dialog dismiss turns it down")
    }
    guard let why = OutsideAgentAccess.refusal(.permissionAnswer, fromAgent: Self.fromAgent, fullAccess: agentsFullAccess) else { return }
    throw Failure("\(why) (\(Self.questionName(question))); dew dialog dismiss turns it down")
  }

  /// Change nothing (MCP's `readOnlyHint`). A screenshot only writes its own file. Not `tab`: it renames and moves pages.
  static let readOnlyCommands: Set<String> = ["version", "status", "windows", "tabs", "wait", "commands", "history", "text", "html",
                                              "elements", "screenshot", "snapshot"]

  /// Commands that only read Dew's own state, synchronously (no page, no engine): they leave the message pump at rest, so
  /// an agent or a rig polling `dew status` doesn't hold its 33 ms busy bound for 2 s (up to ~60 pump wakes a command).
  /// `readOnlyCommands`' others (`wait`, `text`, `html`, `elements`, `screenshot`, `snapshot`) wait on pages: they keep it.
  static let commandsThatLeaveThePumpAtRest: Set<String> = ["help", "version", "status", "windows", "tabs", "commands", "history"]

  /// Whether a request marks pump activity (`notePumpActivity`): every command but those above, by name or alias.
  static func marksPumpActivity(_ argv: [String]) -> Bool {
    guard let first = argv.first?.lowercased() else { return false }  // the help text
    return !commandsThatLeaveThePumpAtRest.contains(aliases[first] ?? first)
  }

  /// What `dew`'s exit statuses mean, for agents (`dew mcp`'s errors, the skill). A command that exits with a new one says
  /// what it means here.
  static let exitStatuses: [Int32: String] = [
    1: "failed (the message says why)", 2: "bad usage (`dew <command> --help`)", 3: "Dew isn't running or didn't start",
    4: "AI agents are off in Dew: the person didn't allow them when Dew asked (don't retry; ask them in your chat), or Dew is closed (`dew launch` opens it, then try again)",
    5: "Dew is signed out or still in its setup: the person finishes that in Dew", 6: "a wait timed out (the page was still loading, or a page's tool didn't answer)",
    7: "the person didn't allow this agent on this site: don't retry, ask them in your chat",
    8: "the person hasn't answered Dew's question yet: ask them to answer it in Dew, then try again",
    10: "the person stopped this agent in Dew: don't retry, ask them in your chat; they resume it from Dew's menu bar item",
    11: "the person answered `ask-human` with Can't, or didn't allow what `dialog ask` put to them: ask them in your chat what to do instead",
    12: "a question to the person is open in Dew (`ask-human`): wait for its answer before acting on that page",
    13: "nothing new was picked (`picked --wait` waits for the person to pick something)",
    14: "the person ended picking without sending anything: ask them in your chat what they meant",
    15: "only the person can allow a page's permission (the camera, notifications…): `dialog ask` puts it to them, `dialog deny` turns it down",
    16: "that command uses Dew's own AI, which is off in Settings › AI: only the person turns it on; don't retry",
    17: "that `ui click` would open a menu Dew can't read the items of, which takes the person's keyboard while Dew is in the background, so nothing was clicked (or a menu opened and Dew closed it): run what it leads to with `dew run` / `dew press` (`dew commands` lists them), or ask the person in your chat. A menu Dew can read comes back as its items instead, exit 0, and `ui pick` picks one",
    18: "that would open a Dew popover or Quick Search while Dew is behind the person's app, which takes their keyboard, so nothing opened: ask the person in your chat to bring Dew forward (or to do it themselves), then try again. With Dew in front it opens as usual",
  ]

  /// Options a tool doesn't offer: a call has to end with its answer, and `--follow` streams until it's stopped (the skill
  /// still lists it for a shell, where Ctrl-C stops it); `--output` names a file (the answer comes back in the call), and
  /// is refused for an agent's call too.
  static let notToolOptions: Set<String> = ["follow", "output"]

  /// Answer with a picture: `--json` names its file (`symbol draw`'s too: `symbol list` has none, and answers in words).
  static let imageCommands: Set<String> = ["screenshot", "symbol"]

  static func catalog() -> DewCatalog {
    let commands = Self.commands.map { command in
      DewCommandInfo(name: command.name, usage: command.usage, summary: command.summary,
                     options: DewCatalog.options(inUsage: command.usage, valueOptions: DewArguments.valueOptions,
                                                   switchOptions: DewArguments.switchOptions).filter { !notToolOptions.contains($0.name) },
                     takesArguments: DewCatalog.takesArguments(usage: command.usage), isTool: !notAgentTools.contains(command.name),
                     readOnly: readOnlyCommands.contains(command.name),
                     image: imageCommands.contains(command.name), ownBudget: commandsWithOwnBudget.contains(command.name))
    }
    return DewCatalog(version: AppVersion.diagnostic(), commands: commands, instructions: DewAgentGuide.mcpInstructions(commands),
                        exitStatuses: Dictionary(uniqueKeysWithValues: exitStatuses.map { (String($0.key), $0.value) }))
  }

  /// Saves the catalog in the profile (`DewWire.catalogFileName`), so `dew mcp` lists this Dew's tools while it's closed
  /// without starting it. At each launch: an update changes it. Only in a build with `dew mcp` (`CommandLineExtras`).
  static func saveCatalog(in profile: URL) {
    guard AppExtras.commandLine != nil else { return }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(catalog()) else { return }
    let file = profile.appendingPathComponent(DewWire.catalogFileName)
    let old = profile.appendingPathComponent(DewWire.oldCatalogFileName)
    Task.detached(priority: .utility) {
      try? data.write(to: file, options: .atomic)
      try? FileManager.default.removeItem(at: old)
    }
  }
}
