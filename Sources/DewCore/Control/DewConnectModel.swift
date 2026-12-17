import Foundation
import Observation

/// Settings › AI › "AI agents", under "Allow agents": the `dew` command first, then a switch per place Dew writes, not
/// per agent: Claude Code's skills folder, the `~/.agents/skills` that the other agents share (one
/// row naming them), and Claude Desktop's MCP settings. A switch shows whether that place is connected, and flipping it
/// connects or disconnects it at once, with backups as `dew connect` makes them: the same `DewConnect`, so a person never
/// needs Terminal. Last, the MCP server for the connected agents that have a shell.
@MainActor
@Observable
public final class DewConnectModel {
  /// This Dew (the app's catalog and profile), set at launch.
  public static var thisDew: (@MainActor () -> DewConnect.Dew)?
  /// A home folder for E2E runs, instead of the person's: their agents' settings are never touched by a test. With it,
  /// the shell's variables are left out and `dew` goes in its `.local/bin` unless `DewCommandInstall.directoriesOverride`
  /// says where.
  public static var homeOverride: URL?
  /// The shell's variables with `homeOverride` (an E2E run's PATH), instead of none.
  public static var environmentOverride: [String: String] = [:]
  /// Which plain skill copies this launch keeps current (`DewSkillCopies.scope`), set at launch; with `homeOverride`,
  /// that home and the projects in it.
  public static var copiesScope: DewSkillCopies.Scope?

  /// The Mac as `dew connect` sees it, `environment` being the shell's (`DewRequest.connectVariables`).
  public static func machine(environment: [String: String]) -> DewConnect.Machine {
    guard let home = homeOverride else {
      return DewConnect.Machine(home: FileManager.default.homeDirectoryForCurrentUser, environment: environment,
                                commandFolders: DewCommandInstall.directoriesOverride ?? DewInstaller.defaultDirectories())
    }
    return DewConnect.Machine(home: home, environment: environmentOverride,
                              commandFolders: DewCommandInstall.directoriesOverride ?? [home.appendingPathComponent(".local/bin", isDirectory: true)])
  }

  /// One place Dew writes, and the agents it's for.
  public struct Row: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable { case skill, mcp }
    /// `skill.claude`, `skill.agents`, `mcp.claude-desktop`: stable, for E2E.
    public var id: String
    public var title: String
    public var agents: [DewConnect.Agent]
    public var kind: Kind
    /// The skills folder, or the settings file.
    public var place: URL
    public var connected: Bool
    /// Why its switch can't change it (a settings file Dew can't read, something there that isn't Dew's).
    public var problem: String?
  }

  public private(set) var machine: DewConnect.Machine?
  /// This Dew, read once when the group opens (its catalog and skill).
  private var dew: DewConnect.Dew?
  public private(set) var rows: [Row] = []
  /// A shared skills folder is one switch, but the person connects every agent that reads it.
  public private(set) var detectedAgents: [DewConnect.Agent] = []
  public var connectedAgents: [DewConnect.Agent] { rows.filter(\.connected).flatMap(\.agents) }
  public private(set) var isLoading = false
  /// The `dew` command's state, and whether its Install button shows.
  public private(set) var commandStatus = ""
  public private(set) var canInstallCommand = false
  public private(set) var commandReady = false
  /// The line that puts the dew command's folder on the PATH, when a new Terminal's PATH lacks it (its Copy button).
  public private(set) var pathLine: String?
  /// Whether all the connected agents with a shell have the MCP server (or the choice for the next connection).
  public private(set) var mcpEverywhere = false
  private var mcpIssue: String?
  /// An agent is connected: Dew's skill link or Claude Desktop's entry is there (the switch's subtitle when off).
  public private(set) var somethingConnected = false
  /// What the last change did to a row, beside its state: a restart it needs, or why it couldn't.
  private var notes: [String: String] = [:]
  /// Plain skill copies (`dew skill install`, `--project`) the person changed, which launches leave as they are: a row
  /// each, with Replace.
  public private(set) var editedCopies: [DewSkillCopies.Copy] = []

  public init() {}

  public var isAvailable: Bool { Self.thisDew != nil }
  /// Looks for agents, with the variables a new Terminal would have (a shell's profile may set `CODEX_HOME`).
  public func load() async {
    isLoading = true
    defer { isLoading = false }
    let variables = Self.homeOverride == nil ? await DewCommandInstall.loginShellVariables(DewRequest.connectVariables) ?? [:] : [:]
    machine = Self.machine(environment: variables)
    dew = Self.thisDew?()
    notes = [:]
    mcpIssue = nil
    refresh(initial: true)
  }

  /// With the switch off: only whether an agent is still connected, without the login shell or every agent's settings:
  /// Dew's two skill links, and Claude Desktop's entry.
  public func glance() {
    guard let dew = Self.thisDew?() else { return }
    let machine = Self.machine(environment: ProcessInfo.processInfo.environment.filter { DewRequest.connectVariables.contains($0.key) })
    let links = [DewConnect.Agent.claudeCode, .codex].compactMap { DewConnect.places($0, on: machine, project: nil).skills }
    let desktop = DewConnect.places(.claudeDesktop, on: machine, project: nil).settings.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    somethingConnected = links.contains { DewConnect.isDews(skill: $0.appendingPathComponent("dew")) }
      || desktop && DewConnect.plan(.init(agents: [.claudeDesktop], parts: [.mcp]), dew: dew, on: machine).steps
        .contains { $0.kind == .mcp && [.unchanged, .update].contains($0.action) }
  }

  // MARK: The rows

  /// Every row's state, read from what's there. On each change, not on each redraw: it reads every settings file.
  private func refresh(initial: Bool = false) {
    guard let machine, let dew else { return }
    let found = DewConnect.detected(on: machine)
    detectedAgents = found
    var rows: [Row] = []
    for agent in found where agent.hasShell {
      guard let skills = DewConnect.places(agent, on: machine, project: nil).skills else { continue }
      if let index = rows.firstIndex(where: { $0.place == skills }) {
        rows[index].agents.append(agent)
      } else {
        rows.append(Row(id: agent == .claudeCode ? "skill.claude" : "skill.agents", title: "", agents: [agent], kind: .skill, place: skills,
                        connected: DewConnect.isDews(skill: skills.appendingPathComponent("dew")), problem: nil))
      }
    }
    for agent in found where !agent.hasShell {
      guard let settings = DewConnect.places(agent, on: machine, project: nil).settings else { continue }
      let state = DewConnect.plan(.init(agents: [agent], parts: [.mcp]), dew: dew, on: machine).steps.first { $0.kind == .mcp }
      rows.append(Row(id: "mcp.\(agent.rawValue)", title: agent.displayName, agents: [agent], kind: .mcp, place: settings,
                      connected: [.unchanged, .update].contains(state?.action), problem: nil))
    }
    let shellAgents = rows.filter { $0.kind == .skill && $0.connected }.flatMap(\.agents)
    // Before the first shell connection the switch is a choice, not an observation of the files.
    if initial, !shellAgents.isEmpty || self.rows.contains(where: { $0.kind == .skill && $0.connected }) {
      // On when every connected agent with a shell has Dew's entry (one alone isn't "all agents").
      let steps = shellAgents.isEmpty ? [] : DewConnect.plan(.init(agents: shellAgents, mcp: true, parts: [.mcp]), dew: dew, on: machine).steps.filter { $0.kind == .mcp }
      mcpEverywhere = !steps.isEmpty && steps.count == shellAgents.count && steps.allSatisfy { [.unchanged, .update].contains($0.action) }
    }
    for index in rows.indices {
      rows[index].title = rows[index].agents.map(\.displayName).joined(separator: ", ")
      // What flipping it would do, and whether that can be done. Taking Dew out skips what isn't Dew's or can't be read,
      // so only connecting can be stopped (otherwise a shared row could get stuck on).
      let connecting = !rows[index].connected
      let plan = DewConnect.plan(request(for: rows[index], on: connecting), dew: dew, on: machine)
      rows[index].problem = plan.steps.first { $0.action == .blocked || connecting && $0.action == .leftAlone }.map { step in
        if step.kind == .command { return "Check the Dew CLI installation below." }
        if step.action == .blocked { return "Can't read its settings file" }
        return step.kind == .skill ? "Its dew skill isn't Dew's: run dew connect --replace" : "Its dew entry isn't Dew's: run dew connect --replace"
      }
    }
    self.rows = rows
    let scope = Self.homeOverride.map { DewSkillCopies.Scope(machine: machine, projects: .under($0)) } ?? Self.copiesScope
    editedCopies = scope.map { DewSkillCopies.refresh(dew: dew, scope: $0, write: false).filter { $0.state == .edited } } ?? []
    somethingConnected = rows.contains(where: \.connected)
    commandStatus(dew: dew, machine: machine)
  }

  /// What a row's switch does: connect it (with the MCP server too for agents with a shell, when that's on), or take
  /// out what Dew put there, the shared folder for its whole group.
  private func request(for row: Row, on: Bool) -> DewConnect.Request {
    switch (row.kind, on) {
    case (.mcp, true): return .init(agents: row.agents, parts: [.command, .mcp])
    case (.mcp, false): return .init(agents: row.agents, remove: true, parts: [.mcp])
    case (.skill, true): return .init(agents: row.agents, mcp: mcpEverywhere ? true : nil, parts: mcpEverywhere ? [.command, .skill, .mcp] : [.command, .skill])
    case (.skill, false): return .init(agents: row.agents, remove: true, parts: [.skill, .mcp])
    }
  }

  /// First setup from Settings. Check the whole selection before writing, including entries the command would skip.
  public func connectAll(_ shown: [DewConnect.Agent]) -> Bool {
    guard !isLoading else { return false }
    refresh()
    guard !shown.isEmpty, shown == detectedAgents else { return false }
    return connect(rows.filter { !$0.connected }) && Set(shown).isSubset(of: connectedAgents)
  }

  private func connect(_ targets: [Row]) -> Bool {
    guard let machine, let dew else { return false }
    let pending = targets.flatMap(\.agents)
    guard !pending.isEmpty else { return false }
    let plan = DewConnect.plan(.init(agents: pending, mcp: mcpEverywhere ? true : nil), dew: dew, on: machine)
    guard !plan.blocked, !plan.steps.contains(where: { $0.action == .leftAlone }) else {
      return false
    }
    let done = DewConnect.apply(plan, dew: dew, on: machine)
    notes["command"] = nil
    recordChanges(done, for: targets)
    refresh(initial: true)
    return !done.steps.contains { $0.action == .failed } && Set(pending).isSubset(of: connectedAgents)
  }

  /// Flips a row: done at once.
  @discardableResult
  public func set(_ row: Row, connected on: Bool) -> Bool {
    guard let machine, let dew, row.problem == nil, row.connected != on else { return false }
    if on {
      refresh()
      guard rows.contains(row) else { return false }
      return connect([row])
    }
    let done = DewConnect.apply(DewConnect.plan(request(for: row, on: on), dew: dew, on: machine), dew: dew, on: machine)
    recordChanges(done, for: [row])
    refresh(initial: true)
    return !done.steps.contains { $0.action == .failed } && !rows.contains { $0.id == row.id && $0.connected }
  }

  /// The MCP server for the connected agents that have a shell: added or taken out at once.
  public func setMCPEverywhere(_ on: Bool) {
    guard let machine, let dew else { return }
    mcpIssue = nil
    let skillRows = rows.filter { $0.kind == .skill && (on ? $0.connected : true) }
    let agents = skillRows.flatMap(\.agents)
    guard skillRows.contains(where: \.connected) else { mcpEverywhere = on; refresh(); return }
    let request = on ? DewConnect.Request(agents: agents, mcp: true, parts: [.command, .mcp]) : .init(agents: agents, remove: true, parts: [.mcp])
    let plan = DewConnect.plan(request, dew: dew, on: machine)
    if let conflict = plan.steps.first(where: { $0.action == .blocked || on && $0.action == .leftAlone }) {
      let name = conflict.agents.first?.displayName ?? "dew command"
      mcpIssue = "Check the settings for \(name) and try again."
    } else {
      let done = DewConnect.apply(plan, dew: dew, on: machine)
      recordChanges(done, for: skillRows)
    }
    // A blocked or partial write must not leave the switch reporting the requested value.
    refresh(initial: true)
  }

  /// Replaces an edited copy with this Dew's skill (what was there goes to the backups).
  public func replace(_ copy: DewSkillCopies.Copy) {
    guard let dew else { return }
    do {
      try DewSkillCopies.replace(copy, dew: dew)
      notes["copy:\(copy.folder.path)"] = nil
    } catch {
      notes["copy:\(copy.folder.path)"] = "Couldn't replace it: \(Self.short(error.localizedDescription))"
    }
    refresh()
  }

  /// An edited copy's row: where it is, and that it's no longer updated.
  public func title(for copy: DewSkillCopies.Copy) -> String {
    machine?.shown(copy.folder) ?? copy.folder.path
  }

  public func subtitle(for copy: DewSkillCopies.Copy) -> String {
    notes["copy:\(copy.folder.path)"] ?? "Edited, not updated"
  }

  public func installCommand() {
    guard let machine, let dew else { return }
    do {
      try DewInstaller.install(dew.tool, into: machine.commandFolders)
      notes["command"] = nil
    } catch {
      notes["command"] = "Couldn't install it: run dew install in Terminal"
    }
    refresh()
  }

  // MARK: What the rows say

  public func status(for row: Row) -> String? { row.problem ?? notes[row.id] }

  /// How the place is connected (the switch says whether), or what to do: short, no paths (the terminal plan has them).
  /// A skill's place while its switch is off says what turning it on does.
  public func subtitle(for row: Row) -> String {
    if let note = status(for: row) { return note }
    switch row.kind {
    case .mcp: return "MCP server"
    case .skill:
      if !row.connected { return "Turn on to add Dew's skill" }
      if mcpEverywhere { return "Skill and MCP server" }
      return row.agents.count > 1 ? "Skill, in one shared folder" : "Skill"
    }
  }

  /// Only agents whose MCP entry actually changed need a restart. A skill folder can cover several of them.
  private func recordChanges(_ done: DewConnect.Plan, for targets: [Row]) {
    mcpIssue = nil
    for row in targets {
      let steps = done.steps.filter { step in step.kind == .command || step.agents.contains { row.agents.contains($0) } }
      let changed = steps.filter { $0.kind == .mcp && $0.changes }.flatMap(\.agents)
      if let failed = steps.first(where: { $0.action == .failed }) {
        notes[row.id] = "Couldn't change it: \(Self.short(failed.reason))"
      } else {
        notes[row.id] = changed.isEmpty ? nil : "Restart \(ListFormatter.localizedString(byJoining: changed.map(\.displayName))) to apply"
      }
    }
  }

  /// A reason's first part, without a path.
  static func short(_ reason: String?) -> String {
    let first = (reason ?? "it failed").split(separator: ";").first.map(String.init) ?? "it failed"
    return first.split(separator: " ").contains { $0.hasPrefix("/") || $0.hasPrefix("~") } ? "it failed" : first
  }

  /// The dew command's row: one short sentence (`commandStatus`), an Install button where Dew can put it, a Copy button
  /// for the PATH line where a new Terminal won't find it.
  private func commandStatus(dew: DewConnect.Dew, machine: DewConnect.Machine) {
    canInstallCommand = false
    commandReady = false
    pathLine = nil
    let folders = machine.commandFolders.map { machine.shown($0) }
    switch DewInstaller.plan(dew.tool, into: machine.commandFolders) {
    case .installed(let link), .otherDew(let link) where !dew.isProduction:
      let folder = link.deletingLastPathComponent()
      switch DewConnect.pathCheck(link: link, tool: dew.tool, machine: machine).state {
      case .fine, .unknown:
        commandReady = true
        commandStatus = "In \(machine.shown(folder))"
      case .shadowed, .missing:
        commandStatus = "Add this line to your shell profile so Terminal finds dew."
        pathLine = DewInstaller.pathLine(for: folder, home: machine.home)
      }
    case .willInstall:
      commandStatus = "Not installed"
      canInstallCommand = true
    case .otherDew:
      commandStatus = "Points at another Dew"
      canInstallCommand = true
    case .notDews(let link):
      commandStatus = "Another dew is in \(machine.shown(link.deletingLastPathComponent()))"
    case .notWritable:
      commandStatus = "Can't install in \(folders.last ?? "~/.local/bin"): run dew install in Terminal"
    }
    if let note = notes["command"] { commandStatus = note }
  }

  /// Why the MCP server isn't for every agent by default, under its switch.
  public var mcpNote: String {
    mcpIssue ?? "Adds \(dew?.toolCount ?? 30) tools to every chat. The skill is lighter."
  }

  /// The main switch's subtitle (Settings › AI › "Allow agents"): with an agent connected, what
  /// it allows; with none, how to connect one.
  public var switchSubtitle: String {
    somethingConnected ? "They can open, read and control pages. Each asks first." : "Connect Claude Code or others with the dew command."
  }
}
