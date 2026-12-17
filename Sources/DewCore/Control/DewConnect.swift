import CryptoKit
import Foundation

/// `dew connect` and Settings › AI › "AI agents": one step that puts `dew` on the PATH, links
/// Dew's skill into the skills folders the agents read and, where it's the better fit, adds `dew mcp` to the agent's
/// MCP settings. Planned first and shown; nothing changes until it's applied. Only Dew's own links and entries are ever
/// replaced or removed: anything else is reported and left as it is.
///
/// Agents that run commands get the skill by default and no MCP server: a skill costs nothing until it's used, while an
/// MCP server's tools load into every one of the agent's conversations. Claude Desktop runs no commands, so it gets the
/// MCP server.
public enum DewConnect {
  public enum Agent: String, CaseIterable, Codable, Sendable {
    case claudeCode = "claude-code", codex, cursor, gemini, opencode, windsurf, vscode, claudeDesktop = "claude-desktop"

    public var displayName: String {
      switch self {
      case .claudeCode: return "Claude Code"
      case .codex: return "Codex"
      case .cursor: return "Cursor"
      case .gemini: return "Gemini CLI"
      case .opencode: return "OpenCode"
      // Windsurf is Devin now; its key and folder (`~/.codeium/windsurf`) keep the old name.
      case .windsurf: return "Devin"
      case .vscode: return "VS Code"
      case .claudeDesktop: return "Claude Desktop"
      }
    }

    /// It runs shell commands, so the skill is enough.
    public var hasShell: Bool { self != .claudeDesktop }

    public init?(named name: String) {
      let name = name.lowercased()
      switch name {
      case "claude": self = .claudeCode
      case "gemini-cli": self = .gemini
      case "code", "vs-code", "copilot": self = .vscode
      case "desktop", "claude-app": self = .claudeDesktop
      case "devin": self = .windsurf
      default:
        guard let agent = Agent(rawValue: name) else { return nil }
        self = agent
      }
    }

    /// What `dew connect` takes: Devin as `devin` or, as before, `windsurf`.
    public static var names: String { allCases.map { $0 == .windsurf ? "devin (or windsurf)" : $0.rawValue }.joined(separator: ", ") }
  }

  /// The Mac's side: the home folder, the variables agents read their folders from (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
  /// `XDG_CONFIG_HOME`) and the PATH, and where `dew` may go (`DewInstaller.defaultDirectories`).
  public struct Machine: Sendable {
    public var home: URL
    public var environment: [String: String]
    public var commandFolders: [URL]

    public init(home: URL, environment: [String: String], commandFolders: [URL]) {
      self.home = home
      self.environment = environment.filter { !$0.value.isEmpty }
      self.commandFolders = commandFolders
    }

    func folder(_ variable: String, else fallback: String) -> URL {
      if let value = environment[variable], value.hasPrefix("/") { return URL(fileURLWithPath: value, isDirectory: true) }
      return home.appendingPathComponent(fallback, isDirectory: true)
    }

    /// `~/…` for a path in the home folder.
    func shown(_ url: URL) -> String {
      let path = url.path, home = self.home.standardizedFileURL.path
      return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
  }

  /// This Dew's side.
  public struct Dew: Sendable {
    /// The tool in the app (`DewInstaller.tool(inApp:)`).
    public var tool: URL
    public var app: URL
    /// A profile other than the app's own (a dev instance's); MCP entries name it.
    public var profile: URL?
    /// The production app, which may re-point another Dew's `dew` link; a dev build uses that link and names itself.
    public var isProduction: Bool
    /// The skill's one copy, which the app rewrites at each launch (`DewAgentGuide.skillCopy(in:)`).
    public var skill: URL
    public var skillText: String
    public var toolCount: Int
    /// Where replaced settings and skills are kept (`<profile>/agent-backups`).
    public var backups: URL

    public init(tool: URL, app: URL, profile: URL?, isProduction: Bool, skill: URL, skillText: String, toolCount: Int, backups: URL? = nil) {
      self.backups = backups ?? skill.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(DewAgentGuide.agentBackupsFolder, isDirectory: true)
      self.tool = tool
      self.app = app
      self.profile = profile
      self.isProduction = isProduction
      self.skill = skill
      self.skillText = skillText
      self.toolCount = toolCount
    }
  }

  public struct Request: Sendable {
    /// None: the agents found on this Mac (to connect), or all of them (to disconnect).
    public var agents: [Agent] = []
    /// Nil: MCP only for agents without a shell.
    public var mcp: Bool?
    /// A repository: its own skill copies and MCP files (with a bare `dew`, for everyone who clones it).
    public var project: URL?
    /// Replace a `dew` entry or skill that isn't Dew's.
    public var replace = false
    public var remove = false
    /// What to plan: by default all of it; Settings' switches each change one part (a skills folder, or MCP entries).
    public var parts: Set<Step.Kind> = [.command, .skill, .mcp]

    public init(agents: [Agent] = [], mcp: Bool? = nil, project: URL? = nil, replace: Bool = false, remove: Bool = false,
                parts: Set<Step.Kind> = [.command, .skill, .mcp]) {
      self.parts = parts
      self.agents = agents
      self.mcp = mcp
      self.project = project
      self.replace = replace
      self.remove = remove
    }
  }

  // MARK: Where agents keep things

  enum EntryStyle { case plain, stdio, opencode, toml }

  struct Places {
    /// There when the agent is: its folder, or its settings file.
    var markers: [URL]
    /// The skills folder it reads that it shares with the most others: `~/.agents/skills` for all but Claude Code, which
    /// reads only its own (each agent's docs, 2026-11). So two links reach every agent, and none loads the skill twice
    /// from folders of its own.
    var skills: URL?
    var settings: URL?
    var section = "mcpServers"
    var style = EntryStyle.plain
  }

  static func places(_ agent: Agent, on machine: Machine, project: URL?) -> Places {
    let home = machine.home
    let config = machine.folder("XDG_CONFIG_HOME", else: ".config")
    let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
    let base = project ?? home
    let shared = agent == .claudeDesktop ? nil
      : agent == .claudeCode ? (project == nil ? machine.folder("CLAUDE_CONFIG_DIR", else: ".claude") : base.appendingPathComponent(".claude")).appendingPathComponent("skills")
      : base.appendingPathComponent(".agents/skills")
    if let project {
      switch agent {
      case .claudeCode: return Places(markers: [], skills: shared, settings: project.appendingPathComponent(".mcp.json"), style: .stdio)
      case .codex: return Places(markers: [], skills: shared, settings: project.appendingPathComponent(".codex/config.toml"), style: .toml)
      case .cursor: return Places(markers: [], skills: shared, settings: project.appendingPathComponent(".cursor/mcp.json"))
      case .gemini: return Places(markers: [], skills: shared, settings: project.appendingPathComponent(".gemini/settings.json"))
      case .opencode: return Places(markers: [], skills: shared, settings: jsonc(project.appendingPathComponent("opencode")), section: "mcp", style: .opencode)
      case .windsurf: return Places(markers: [], skills: shared, settings: nil)
      case .vscode: return Places(markers: [], skills: shared, settings: project.appendingPathComponent(".vscode/mcp.json"), section: "servers", style: .stdio)
      case .claudeDesktop: return Places(markers: [], skills: nil, settings: nil)
      }
    }
    switch agent {
    case .claudeCode:
      // Claude Code keeps its user settings file inside a CLAUDE_CONFIG_DIR, else beside its folder.
      let folder = machine.folder("CLAUDE_CONFIG_DIR", else: ".claude")
      let settings = machine.environment["CLAUDE_CONFIG_DIR"] != nil ? folder.appendingPathComponent(".claude.json") : home.appendingPathComponent(".claude.json")
      return Places(markers: [folder, settings], skills: shared, settings: settings, style: .stdio)
    case .codex:
      let folder = machine.folder("CODEX_HOME", else: ".codex")
      return Places(markers: [folder], skills: shared, settings: folder.appendingPathComponent("config.toml"), style: .toml)
    case .cursor:
      let folder = home.appendingPathComponent(".cursor")
      return Places(markers: [folder], skills: shared, settings: folder.appendingPathComponent("mcp.json"))
    case .gemini:
      let folder = home.appendingPathComponent(".gemini")
      return Places(markers: [folder], skills: shared, settings: folder.appendingPathComponent("settings.json"))
    case .opencode:
      let folder = config.appendingPathComponent("opencode")
      return Places(markers: [folder], skills: shared, settings: jsonc(folder.appendingPathComponent("opencode")), section: "mcp", style: .opencode)
    case .windsurf:
      let folder = home.appendingPathComponent(".codeium/windsurf")
      return Places(markers: [folder], skills: shared, settings: folder.appendingPathComponent("mcp_config.json"))
    case .vscode:
      let folder = support.appendingPathComponent("Code/User")
      return Places(markers: [folder], skills: shared, settings: folder.appendingPathComponent("mcp.json"), section: "servers", style: .stdio)
    case .claudeDesktop:
      let folder = support.appendingPathComponent("Claude")
      return Places(markers: [folder], skills: nil, settings: folder.appendingPathComponent("claude_desktop_config.json"))
    }
  }

  /// `base.jsonc` when that's the one there, else `base.json`.
  static func jsonc(_ base: URL) -> URL {
    let commented = base.appendingPathExtension("jsonc")
    return FileManager.default.fileExists(atPath: commented.path) ? commented : base.appendingPathExtension("json")
  }

  /// The agents this Mac has: their folders or settings are there.
  public static func detected(on machine: Machine) -> [Agent] {
    Agent.allCases.filter { agent in places(agent, on: machine, project: nil).markers.contains { FileManager.default.fileExists(atPath: $0.path) } }
  }

  // MARK: The plan

  public struct Step: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case command, skill, mcp }
    public enum Action: String, Codable, Sendable {
      case add, update, unchanged, remove
      /// Not Dew's: reported, not touched.
      case leftAlone = "left-alone"
      /// Can't be done (a file Dew can't read); nothing is changed while one is in the plan.
      case blocked
      case failed
    }

    /// Who it's for: none for the `dew` command, every agent that reads a skills folder for its skill.
    public var agents: [Agent]
    public var kind: Kind
    public var action: Action
    public var path: String
    /// Why, for left alone, blocked and failed.
    public var reason: String?
    /// Where what was there went: a settings file's copy, or a skill folder `--replace` replaced.
    public var backup: String?

    public var changes: Bool { [.add, .update, .remove].contains(action) }
  }

  /// An MCP entry's change: what the file's `dew` entry is (`entry`, "" for none) and what to do about it, worked out
  /// again from the file as it is when it's written.
  struct EntryEdit {
    var action: Step.Action
    var reason: String?
    var after: Data?
    var entry: String
  }

  enum Work {
    case none
    case install
    case link(URL)
    case copy(URL)
    case delete(URL)
    /// An MCP entry in `file`: `redo` makes the change from the file's bytes, and it's written only when the entry is
    /// still `entry` (the rest of the file may have changed: Claude Code rewrites its own all the time).
    case edit(URL, entry: String, redo: (Data?) throws -> EntryEdit?)
  }

  public struct Plan {
    public var agents: [Agent]
    public var steps: [Step]
    var work: [Work]
    /// The PATH: not on it, or another `dew` first.
    public var notes: [String]
    public var removing: Bool
    /// The repository a `--project` plan is for: its skill copies are recorded, so launches keep them current
    /// (`DewSkillCopies`).
    public var project: URL?
    /// The same plan has the same one: what `dew connect --yes --expect` checks, so what's done is what was shown.
    /// Made from the steps and each MCP entry before and after, not whole files.
    public var fingerprint: String

    public var changes: Bool { steps.contains(where: \.changes) }
    public var blocked: Bool { steps.contains { $0.action == .blocked } }
  }

  public static func plan(_ request: Request, dew: Dew, on machine: Machine) -> Plan {
    var agents = request.agents
    if agents.isEmpty { agents = request.remove ? Agent.allCases : detected(on: machine) }
    var steps: [Step] = [], work: [Work] = [], notes: [String] = [], signature = Data()
    func add(_ step: Step, _ job: Work) {
      steps.append(step)
      work.append(job)
    }

    var command = DewInstaller.toolName
    var extraArguments: [String] = []
    var ownTool = false
    if !request.remove, request.parts.contains(.command) || request.parts.contains(.mcp) {
      let planned = DewInstaller.plan(dew.tool, into: machine.commandFolders)
      var link: URL?
      switch planned {
      case .installed(let url):
        link = url
        add(Step(agents: [], kind: .command, action: .unchanged, path: url.path), .none)
      case .willInstall(let url):
        link = url
        add(Step(agents: [], kind: .command, action: .add, path: url.path), .install)
      case .otherDew(let url) where !dew.isProduction:
        // A dev build leaves the person's link alone, and its entries run its own `dew`: the other Dew's may be older,
        // without `dew mcp` (an installed 0.0.42, live run 2026-11-04).
        link = url
        ownTool = true
        add(Step(agents: [], kind: .command, action: .unchanged, path: url.path, reason: "another Dew's: MCP entries use this build's own dew"), .none)
      case .otherDew(let url):
        link = url
        add(Step(agents: [], kind: .command, action: .update, path: url.path), .install)
      case .notDews(let url):
        add(Step(agents: [], kind: .command, action: .blocked, path: url.path,
                 reason: "a different dew is there; move it, or replace it with dew install --force"), .none)
      case .notWritable:
        add(Step(agents: [], kind: .command, action: .blocked, path: machine.commandFolders.map(\.path).joined(separator: " or "),
                 reason: "Dew can't write there"), .none)
      }
      if let link { notes += pathCheck(link: link, tool: dew.tool, machine: machine).notes }
      // A project's entries are for everyone who clones it: a bare `dew`, and nothing of this Mac's.
      if request.project == nil { command = ownTool ? dew.tool.path : link?.path ?? dew.tool.path }
    }
    if let profile = dew.profile { extraArguments = ["--profile", profile.path] + extraArguments }
    let arguments = (request.project == nil ? extraArguments : []) + ["mcp"]

    // The skills folders, each once, named for every agent here that reads it: the ones chosen and the others. A folder
    // belongs to its group: connecting Codex gives Cursor the skill too, and disconnecting Cursor takes it from Codex too
    // (one row per place Dew writes).
    let found = request.project == nil ? Set(detected(on: machine)) : []
    var folders: [URL] = []
    var readers: [URL: Set<Agent>] = [:]
    for agent in Agent.allCases where request.parts.contains(.skill) && agent.hasShell && (agents.contains(agent) || found.contains(agent)) {
      guard let skills = places(agent, on: machine, project: request.project).skills else { continue }
      let folder = skills.appendingPathComponent("dew", isDirectory: true)
      if agents.contains(agent), !folders.contains(folder) { folders.append(folder) }
      readers[folder, default: []].insert(agent)
    }
    for folder in folders {
      let all = Agent.allCases.filter { readers[folder]?.contains($0) == true }
      let made = request.project == nil ? skillLink(folder, agents: all, dew: dew, request: request)
        : skillCopy(folder, agents: all, dew: dew, request: request)
      var step = made.0
      let job = made.1
      if all.count > 1, step?.reason == nil, [.add, .remove].contains(step?.action) { step?.reason = "they share it" }
      if let step { add(step, job) }
    }
    for agent in agents {
      let places = places(agent, on: machine, project: request.project)
      guard request.parts.contains(.mcp), let settings = places.settings, request.remove || (request.mcp ?? !agent.hasShell) else { continue }
      let desired = entry(places.style, command: command, arguments: arguments)
      guard let (step, job, edit) = mcpChange(settings, places: places, agent: agent, desired: desired, request: request) else { continue }
      add(step, job)
      let wanted = (try? JSONSerialization.data(withJSONObject: DewJSONC.Ordered.object(desired).plain, options: [.sortedKeys])) ?? Data()
      signature += Data(edit.entry.utf8) + wanted
    }

    // Sorted keys: an encoder's own key order changes from one encoding to the next, and the plan shown must match the plan
    // done.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let digest = SHA256.hash(data: Data((try? encoder.encode(steps)) ?? Data()) + signature)
    let fingerprint = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    return Plan(agents: agents, steps: steps, work: work, notes: notes, removing: request.remove, project: request.project, fingerprint: fingerprint)
  }

  /// Whether agents that run `dew` get this one: the link's folder is on the PATH, and no other `dew` comes first.
  public enum PathState: Equatable, Sendable { case fine, unknown, shadowed, missing }

  /// The PATH's state for `link`, and what the plan says about it.
  static func pathCheck(link: URL, tool: URL, machine: Machine) -> (state: PathState, notes: [String]) {
    guard let path = machine.environment["PATH"] else { return (.unknown, []) }
    let folder = link.deletingLastPathComponent()
    var notes: [String] = []
    let ours = tool.resolvingSymlinksInPath().standardizedFileURL.path
    for entry in path.split(separator: ":") where entry.hasPrefix("/") {
      let directory = URL(fileURLWithPath: String(entry), isDirectory: true)
      if DewInstaller.isOnPATH(folder, path: directory.path) { return (notes.isEmpty ? .fine : .shadowed, notes) }
      let other = directory.appendingPathComponent(DewInstaller.toolName)
      if FileManager.default.isExecutableFile(atPath: other.path), other.resolvingSymlinksInPath().standardizedFileURL.path != ours {
        notes.append("Another dew at \(machine.shown(other)) comes first on your PATH, so agents that run dew get that one. Remove it, or put \(machine.shown(folder)) before it.")
      }
    }
    notes.append("\(machine.shown(folder)) isn't on your PATH, so agents can't run dew yet. Add this to your shell profile: \(DewInstaller.pathLine(for: folder, home: machine.home))")
    return (.missing, notes)
  }

  /// A skill folder that's Dew's: a link to a Dew profile's copy, or a folder with only Dew's `SKILL.md` in it (from
  /// `dew skill install`).
  static func isDews(skill folder: URL) -> Bool {
    let files = FileManager.default
    if let destination = try? files.destinationOfSymbolicLink(atPath: folder.path) {
      let target = URL(fileURLWithPath: destination, relativeTo: folder.deletingLastPathComponent()).standardizedFileURL
      if target.path.hasSuffix("/\(DewAgentGuide.skillCopyFolder)/dew") { return true }
      return (try? String(contentsOf: target.appendingPathComponent("SKILL.md"), encoding: .utf8))?.contains(DewAgentGuide.marker) ?? false
    }
    guard let contents = try? files.contentsOfDirectory(atPath: folder.path), contents.contains("SKILL.md"),
          Set(contents).isSubset(of: ["SKILL.md", ".DS_Store"]) else { return false }
    return (try? String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8))?.contains(DewAgentGuide.marker) ?? false
  }

  /// Whether replacing or taking out the skill folder there keeps it in the backups first: anything that isn't Dew's,
  /// and a plain copy of Dew's whose text isn't this Dew's (the person may have edited it). A link, or a copy that's this
  /// Dew's text, goes as it is.
  static func keepsCopy(of folder: URL, dew: Dew) -> Bool {
    guard isDews(skill: folder) else { return true }
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil else { return false }
    return (try? String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8)) != dew.skillText
  }

  static func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

  static func skillLink(_ folder: URL, agents: [Agent], dew: Dew, request: Request) -> (Step?, Work) {
    let step = { (action: Step.Action, reason: String?) in Step(agents: agents, kind: .skill, action: action, path: folder.path, reason: reason) }
    let there = exists(folder)
    if request.remove {
      guard there else { return (nil, .none) }
      return isDews(skill: folder) ? (step(.remove, nil), .delete(folder)) : (step(.leftAlone, "not Dew's"), .none)
    }
    guard there else { return (step(.add, nil), .link(folder)) }
    if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path),
       URL(fileURLWithPath: destination, relativeTo: folder.deletingLastPathComponent()).standardizedFileURL.path == dew.skill.standardizedFileURL.path {
      return (step(.unchanged, nil), .none)
    }
    if isDews(skill: folder) || request.replace { return (step(.update, nil), .link(folder)) }
    return (step(.leftAlone, "not Dew's; --replace replaces it"), .none)
  }

  static func skillCopy(_ folder: URL, agents: [Agent], dew: Dew, request: Request) -> (Step?, Work) {
    let step = { (action: Step.Action, reason: String?) in Step(agents: agents, kind: .skill, action: action, path: folder.path, reason: reason) }
    let file = folder.appendingPathComponent("SKILL.md")
    let existing = try? String(contentsOf: file, encoding: .utf8)
    if request.remove {
      guard exists(folder) else { return (nil, .none) }
      return isDews(skill: folder) ? (step(.remove, nil), .delete(folder)) : (step(.leftAlone, "not Dew's"), .none)
    }
    guard let existing else {
      return exists(folder) && !request.replace ? (step(.leftAlone, "not Dew's; --replace replaces it"), .none) : (step(.add, nil), .copy(folder))
    }
    if existing == dew.skillText { return (step(.unchanged, nil), .none) }
    if existing.contains(DewAgentGuide.marker) || request.replace { return (step(.update, nil), .copy(folder)) }
    return (step(.leftAlone, "not Dew's; --replace replaces it"), .none)
  }

  // MARK: MCP entries

  static let serverName = "dew"

  /// The entry each agent's settings take for `dew mcp`.
  static func entry(_ style: EntryStyle, command: String, arguments: [String]) -> [(String, DewJSONC.Ordered)] {
    switch style {
    case .plain: return [("command", .string(command)), ("args", .strings(arguments))]
    case .stdio: return [("type", .string("stdio")), ("command", .string(command)), ("args", .strings(arguments))]
    case .opencode: return [("type", .string("local")), ("command", .strings([command] + arguments)), ("enabled", .bool(true))]
    // A call can wait on the person (a dialog, ask-human): Codex's own limit is a minute.
    case .toml: return [("command", .string(command)), ("args", .strings(arguments)), ("tool_timeout_sec", .int(600))]
    }
  }

  /// An entry's command line, however the agent writes it.
  static func commandLine(_ entry: [String: Any]) -> [String]? {
    if let list = entry["command"] as? [String] { return list }
    guard let command = entry["command"] as? String else { return nil }
    return [command] + ((entry["args"] as? [String]) ?? [])
  }

  /// `dew … mcp`, from any Dew.
  static func isDews(commandLine: [String]?) -> Bool {
    guard let line = commandLine, let first = line.first else { return false }
    return URL(fileURLWithPath: first).lastPathComponent == DewInstaller.toolName && line.dropFirst().contains("mcp")
  }

  /// A removal's note on a settings file it couldn't read: skipped, not blocking the rest.
  static let unreadable = "Dew can't read it, so there's nothing of Dew's to take out"

  static func mcpChange(_ settings: URL, places: Places, agent: Agent, desired: [(String, DewJSONC.Ordered)],
                        request: Request) -> (Step, Work, EntryEdit)? {
    // A link (dotfiles kept in a repository) is followed, so the link stays.
    let file = settings.resolvingSymlinksInPath()
    let redo = { (data: Data?) throws -> EntryEdit? in try entryEdit(data, places: places, desired: desired, request: request) }
    let before: Data?
    if exists(file) {
      guard let data = try? Data(contentsOf: file) else {
        // Taking Dew out of a file it can't read: there's nothing of Dew's it could take out.
        let edit = EntryEdit(action: request.remove ? .leftAlone : .blocked, reason: request.remove ? unreadable : "Dew can't read it", after: nil, entry: "")
        return (Step(agents: [agent], kind: .mcp, action: edit.action, path: settings.path, reason: edit.reason), .none, edit)
      }
      before = data
    } else {
      if request.remove { return nil }
      before = nil
    }
    let edit: EntryEdit
    do {
      guard let found = try redo(before) else { return nil }
      edit = found
    } catch {
      edit = EntryEdit(action: request.remove ? .leftAlone : .blocked, reason: request.remove ? "\(unreadable): \(error)" : "\(error)", after: nil, entry: "")
    }
    let step = Step(agents: [agent], kind: .mcp, action: edit.action, path: settings.path, reason: edit.reason)
    return (step, step.changes ? .edit(file, entry: edit.entry, redo: redo) : .none, edit)
  }

  /// What to do about the `dew` entry in a settings file's `data`; nil when there's nothing to say (no entry to remove).
  static func entryEdit(_ data: Data?, places: Places, desired: [(String, DewJSONC.Ordered)], request: Request) throws -> EntryEdit? {
    let wanted = DewJSONC.Ordered.object(desired).plain as? [String: Any] ?? [:]
    let different = "a different \"dew\" server" + (request.remove ? "" : "; --replace replaces it")
    if places.style == .toml {
      let toml = try DewTOML(data ?? Data())
      guard let table = try toml.server(serverName) else {
        return request.remove ? nil : EntryEdit(action: .add, after: try toml.setting(server: serverName, to: desired.map { ($0.0, tomlValue($0.1)) }), entry: "")
      }
      let entry = toml.lines[table.lines].joined(separator: "\n")
      let existing = [table.command].compactMap { $0 } + (table.args ?? [])
      let ours = isDews(commandLine: existing)
      if request.remove {
        return ours ? EntryEdit(action: .remove, after: try toml.removing(server: serverName), entry: entry) : EntryEdit(action: .leftAlone, reason: different, entry: entry)
      }
      if existing == commandLine(wanted) { return EntryEdit(action: .unchanged, entry: entry) }
      guard ours || request.replace else { return EntryEdit(action: .leftAlone, reason: different, entry: entry) }
      // Dew's own: only its keys change, so the person's env table and other settings stay. Another server's, replaced
      // (`--replace`): all of it.
      let values = desired.map { ($0.0, tomlValue($0.1)) }
      let after = ours ? try toml.updating(server: serverName, with: values) : try toml.setting(server: serverName, to: values)
      return EntryEdit(action: .update, after: after, entry: entry)
    }
    let json = try DewJSONC(data ?? Data())
    guard let existing = try json.value(places.section, serverName) else {
      return request.remove ? nil : EntryEdit(action: .add, after: try json.setting(places.section, serverName, to: .object(desired)), entry: "")
    }
    let entry = String(decoding: (try? JSONSerialization.data(withJSONObject: existing, options: [.sortedKeys, .fragmentsAllowed])) ?? Data(), as: UTF8.self)
    let fields = existing as? [String: Any]
    let ours = isDews(commandLine: fields.flatMap(commandLine))
    if request.remove {
      return ours ? EntryEdit(action: .remove, after: try json.removing(places.section, serverName), entry: entry) : EntryEdit(action: .leftAlone, reason: different, entry: entry)
    }
    if let fields, commandLine(fields) == commandLine(wanted),
       wanted["type"] == nil || (fields["type"] as? String).map({ $0 == wanted["type"] as? String }) ?? true {
      return EntryEdit(action: .unchanged, entry: entry)
    }
    guard ours || request.replace else { return EntryEdit(action: .leftAlone, reason: different, entry: entry) }
    // The person's own additions (env, a timeout) stay; a command written as `args` goes when the agent wants one list.
    let owned = Set(desired.map(\.0) + ["args"])
    let kept = (ours ? fields ?? [:] : [:]).filter { !owned.contains($0.key) }.sorted { $0.key < $1.key }
    return EntryEdit(action: .update, after: try json.setting(places.section, serverName, to: .object(desired + kept.map { ($0.key, .json($0.value)) })), entry: entry)
  }

  static func tomlValue(_ value: DewJSONC.Ordered) -> DewTOML.Value {
    switch value {
    case .string(let text): return .string(text)
    case .strings(let list): return .strings(list)
    case .int(let number): return .int(number)
    case .bool(let flag): return .raw(flag ? "true" : "false")
    case .object, .json: return .raw("{}")
    }
  }

  // MARK: Doing it

  public struct Failure: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
  }

  /// Does what `plan` says, step by step; a step that fails is marked and the others still happen. Each settings file is
  /// read again and its change made again from what's there; it's written only when Dew's entry is still as planned.
  /// What's replaced is kept in Dew's own folder (`Dew.backups`), the person's alone, the last few per file.
  public static func apply(_ plan: Plan, dew: Dew, on machine: Machine, now: Date = Date()) -> Plan {
    var result = plan
    guard !plan.blocked else { return result }
    let files = FileManager.default
    let stamp = { () -> String in
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.dateFormat = "yyyyMMdd-HHmmss"
      return formatter.string(from: now)
    }()
    // The copy the links point at, there and current before any link is made.
    if !plan.removing, plan.work.contains(where: { if case .link = $0 { return true }; return false }) {
      _ = try? DewAgentGuide.install(dew.skillText, in: dew.skill, force: true)
    }
    for index in plan.steps.indices {
      do {
        switch plan.work[index] {
        case .none:
          continue
        case .install:
          let link = try DewInstaller.install(dew.tool, into: machine.commandFolders)
          guard link.path == plan.steps[index].path else { throw Failure(message: "dew went to \(link.path) instead") }
        case .link(let folder):
          try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
          let kept = try replace(folder, keepingIn: keepsCopy(of: folder, dew: dew) ? backupFolder(for: folder, dew: dew, stamp: stamp) : nil) {
            try files.createSymbolicLink(at: $0, withDestinationURL: dew.skill)
          }
          result.steps[index].backup = kept?.path
        case .copy(let folder):
          if exists(folder), keepsCopy(of: folder, dew: dew) {
            let kept = backupFolder(for: folder, dew: dew, stamp: stamp)
            try files.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.moveItem(at: folder, to: kept)
            result.steps[index].backup = kept.path
          }
          _ = try DewAgentGuide.install(dew.skillText, in: folder, force: true)
        case .delete(let folder):
          if keepsCopy(of: folder, dew: dew) {
            let kept = backupFolder(for: folder, dew: dew, stamp: stamp)
            try files.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try files.moveItem(at: folder, to: kept)
            result.steps[index].backup = kept.path
          } else {
            try files.removeItem(at: folder)
          }
        case .edit(let file, let entry, let redo):
          result.steps[index].backup = try edit(file, entry: entry, redo: redo, dew: dew, stamp: stamp)?.path
        }
      } catch {
        result.steps[index].action = .failed
        result.steps[index].reason = (error as? DewInstaller.Failure)?.description ?? (error as? Failure)?.message ?? error.localizedDescription
      }
    }
    recordCopies(result, dew: dew)
    return result
  }

  /// A project's skill copies that are this Dew's text, recorded so each launch keeps them current (`DewSkillCopies`):
  /// after `apply`, and for a plan with nothing to change (copies an older Dew wrote, already current).
  public static func recordCopies(_ plan: Plan, dew: Dew) {
    guard plan.project != nil, !plan.removing else { return }
    for step in plan.steps where step.kind == .skill && [.add, .update, .unchanged].contains(step.action) {
      let folder = URL(fileURLWithPath: step.path, isDirectory: true)
      guard (try? String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8)) == dew.skillText else { continue }
      DewSkillCopies.record(folder, text: dew.skillText, project: true, dew: dew)
    }
  }

  /// One MCP entry's change, made on the file as it is now. Another program writing the file meanwhile (Claude Code
  /// saves its own often) means trying again from its new bytes, a few times.
  static func edit(_ file: URL, entry: String, redo: (Data?) throws -> EntryEdit?, dew: Dew, stamp: String) throws -> URL? {
    for _ in 0..<3 {
      let current = exists(file) ? try Data(contentsOf: file) : nil
      guard let change = try redo(current), change.entry == entry, change.action != .unchanged, let after = change.after else {
        throw Failure(message: "Dew's entry there changed since the plan was made; run this again")
      }
      let backup = try current.map { try keep($0, of: file, dew: dew, stamp: stamp) }
      if try write(after, to: file, ifStill: current) { return backup }
      if let backup { try? FileManager.default.removeItem(at: backup) }
    }
    throw Failure(message: "it keeps changing; try again once the agent is closed")
  }

  /// Backups go in `Dew.backups/<file name>-<hash of its path>/`, 0600 in a 0700 folder: settings files hold keys (Claude
  /// Code's its sign-in), and a copy beside one could land in a dotfiles repository. The last `keptBackups` stay.
  static let keptBackups = 5

  static func keep(_ data: Data, of file: URL, dew: Dew, stamp: String) throws -> URL {
    let files = FileManager.default
    let digest = SHA256.hash(data: Data(file.standardizedFileURL.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    let folder = dew.backups.appendingPathComponent("\(file.lastPathComponent)-\(digest)", isDirectory: true)
    try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // `<time>`, then `<time>-2`… for more in the same second: never a name used before, so the oldest sort first.
    func order(_ name: String) -> (String, Int) { (String(name.prefix(stamp.count)), Int(name.dropFirst(stamp.count + 1)) ?? 1) }
    let names = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []
    let count = (names.filter { $0.hasPrefix(stamp) }.map { order($0).1 }.max() ?? 0) + 1
    let backup = folder.appendingPathComponent(count == 1 ? stamp : "\(stamp)-\(count)")
    guard files.createFile(atPath: backup.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
      throw Failure(message: "couldn't keep a copy in \(folder.path)")
    }
    for old in (names + [backup.lastPathComponent]).sorted(by: { order($0) < order($1) }).dropLast(keptBackups) {
      try? files.removeItem(at: folder.appendingPathComponent(old))
    }
    return backup
  }

  /// Where a skill folder that isn't Dew's goes when `--replace` replaces it.
  static func backupFolder(for folder: URL, dew: Dew, stamp: String) -> URL {
    let digest = SHA256.hash(data: Data(folder.standardizedFileURL.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    return dew.backups.appendingPathComponent("skills/\(folder.lastPathComponent)-\(digest)-\(stamp)", isDirectory: true)
  }

  /// `url` swapped for what `make` puts at a path beside it, in one rename, so nothing is ever missing. A folder there
  /// steps aside first (`rename` can't put a link over one) and goes to `keepingIn` when given, else away.
  @discardableResult
  static func replace(_ url: URL, keepingIn kept: URL? = nil, make: (URL) throws -> Void) throws -> URL? {
    let files = FileManager.default
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".dew-\(UUID().uuidString)")
    try make(temporary)
    var isDirectory: ObjCBool = false
    let isFolder = (try? files.destinationOfSymbolicLink(atPath: url.path)) == nil && files.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    guard isFolder || kept != nil && exists(url) else {
      if rename(temporary.path, url.path) != 0 {
        try? files.removeItem(at: temporary)
        throw Failure(message: String(cString: strerror(errno)))
      }
      return nil
    }
    let aside = url.deletingLastPathComponent().appendingPathComponent(".dew-old-\(UUID().uuidString)")
    try files.moveItem(at: url, to: aside)
    if rename(temporary.path, url.path) != 0 {
      try? files.moveItem(at: aside, to: url)
      try? files.removeItem(at: temporary)
      throw Failure(message: "couldn't put the link there")
    }
    guard let kept else {
      try? files.removeItem(at: aside)
      return nil
    }
    try files.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try files.moveItem(at: aside, to: kept)
    return kept
  }

  /// Written beside the file and renamed over it, with the file's permissions (new settings files are the person's
  /// alone: they can hold keys). With `ifStill`, only while the file is still those bytes; false when it isn't.
  @discardableResult
  static func write(_ data: Data, to file: URL, ifStill expected: Data?? = .none) throws -> Bool {
    let files = FileManager.default
    try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let permissions = (try? files.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.int16Value ?? 0o600
    var unchanged = true
    do {
      try replace(file) { temporary in
        guard files.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: permissions]) else {
          throw Failure(message: "couldn't write beside it")
        }
        // Read last, just before the rename: the window for another writer is the rename alone.
        if case .some(let wanted) = expected, (exists(file) ? try? Data(contentsOf: file) : nil) != wanted {
          unchanged = false
          try? files.removeItem(at: temporary)
          throw Failure(message: "changed")
        }
      }
    } catch where !unchanged {
      return false
    }
    return true
  }

  /// The skill links a data-folder move left pointing at nothing: re-pointed at this Dew's copy, at launch, by the app
  /// on its own profile only (a dev instance never takes the person's links).
  public static func repointMovedSkills(dew: Dew, on machine: Machine) {
    guard dew.isProduction, dew.profile == nil else { return }
    let files = FileManager.default
    for agent in [Agent.claudeCode, .codex] {
      guard let skills = places(agent, on: machine, project: nil).skills else { continue }
      let folder = skills.appendingPathComponent("dew")
      guard let destination = try? files.destinationOfSymbolicLink(atPath: folder.path),
            destination.hasSuffix("/\(DewAgentGuide.skillCopyFolder)/dew"), destination != dew.skill.path,
            !files.fileExists(atPath: destination) else { continue }
      try? replace(folder) { try files.createSymbolicLink(at: $0, withDestinationURL: dew.skill) }
    }
  }

  // MARK: Saying it

  static func label(_ step: Step) -> String {
    step.kind == .command ? "dew command" : step.agents.map(\.displayName).joined(separator: ", ")
  }

  /// The plan, or what was done, for a person: a line per step, then the notes.
  public static func text(_ plan: Plan, done: Bool, machine: Machine, dew: Dew) -> String {
    var lines: [String] = []
    if plan.steps.isEmpty {
      lines.append(plan.removing ? "Dew isn't connected to any agent here." : "No AI agents found here. Name one: dew connect <agent> (\(Agent.names)).")
      return lines.joined(separator: "\n")
    }
    let names = plan.agents.filter { agent in plan.steps.contains { $0.agents.contains(agent) } }.map(\.displayName)
    if !done {
      let verb = plan.removing ? "Disconnecting Dew from" : "Connecting Dew to"
      if !names.isEmpty {
        lines.append("\(verb) \(ListFormatter.localizedString(byJoining: names)):")
      } else if !plan.removing, plan.agents.isEmpty {
        // Only the command: no agent's folder is here.
        lines.append("No AI agents found here, so only the dew command. Name one to connect it: dew connect <agent> (\(Agent.names)).")
      } else {
        lines.append(plan.removing ? "Disconnecting Dew:" : "Connecting Dew:")
      }
    }
    for step in plan.steps {
      lines.append("  \(label(step)): \(phrase(step, done: done, machine: machine))")
    }
    if done || plan.removing || plan.blocked {
      if plan.blocked { lines.append("Nothing was changed: fix what's blocked, then run this again.") }
    } else {
      lines.append("")
      lines.append(explanation(plan, dew: dew))
    }
    if !plan.notes.isEmpty, !plan.removing {
      lines.append("")
      lines += plan.notes
    }
    if done, plan.steps.contains(where: { $0.backup != nil }) {
      lines.append("What was replaced is kept in \(machine.shown(dew.backups)).")
    }
    if done, plan.steps.contains(where: { $0.kind == .mcp && $0.changes }) {
      lines.append("Restart the agents whose MCP settings changed.")
    }
    return lines.joined(separator: "\n")
  }

  static func explanation(_ plan: Plan, dew: Dew) -> String {
    "Agents that run commands get Dew's skill, which costs nothing until it's used; an MCP server's \(dew.toolCount) tools would " +
      "load into every conversation. Claude Desktop runs no commands, so it gets the MCP server. --mcp adds it for every " +
      "agent, --no-mcp for none."
  }

  static func phrase(_ step: Step, done: Bool, machine: Machine) -> String {
    let path = machine.shown(URL(fileURLWithPath: step.path))
    let because = step.reason.map { ": \($0)" } ?? ""
    switch (step.kind, step.action) {
    case (_, .blocked): return "can't use \(path)\(because)"
    case (_, .failed): return "couldn't change \(path)\(because)"
    case (_, .leftAlone): return "\(path) left alone\(because)"
    case (.command, .add): return done ? "installed at \(path)" : "install at \(path)"
    case (.command, .update): return done ? "\(path) now points at this Dew" : "point \(path) at this Dew"
    case (.command, _): return "at \(path)" + (step.reason.map { " (\($0))" } ?? "")
    case (.skill, .add): return (done ? "skill at \(path)" : "skill: add \(path)") + (step.reason.map { " (\($0))" } ?? "")
    case (.skill, .update): return done ? "skill at \(path), updated" : "skill: update \(path)"
    case (.skill, .unchanged): return "skill already at \(path)"
    case (.skill, .remove): return (done ? "skill removed from \(path)" : "skill: remove \(path)") + (step.reason.map { " (\($0))" } ?? "")
    case (.mcp, .add): return done ? "MCP server added to \(path)" : "MCP: add \"dew\" to \(path)"
    case (.mcp, .update): return done ? "MCP server updated in \(path)" : "MCP: update \"dew\" in \(path)"
    case (.mcp, .unchanged): return "MCP server already in \(path)"
    case (.mcp, .remove): return done ? "MCP server removed from \(path)" : "MCP: remove \"dew\" from \(path)"
    }
  }

  /// For `--json`.
  public static func data(_ plan: Plan, done: Bool) -> [String: Any] {
    let steps = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(plan.steps))) ?? []
    let status = plan.blocked ? "blocked" : plan.steps.contains { $0.action == .failed } ? "failed" : done ? "done" : plan.changes ? "planned" : "unchanged"
    return ["status": status, "steps": steps, "notes": plan.notes, "fingerprint": plan.fingerprint, "agents": plan.agents.map(\.rawValue)]
  }
}
