import AppKit
import DewCore
import Observation

@MainActor
@Observable
final class AgentsSettingsState {
  let connect = DewConnectModel()
  @ObservationIgnored var started = false
  var issue: String?
}

/// Outside agents in AI settings, or Advanced in a build without AI.
@MainActor
enum AgentsSettings {
  static func group(env: CommandEnvironment, app: AppState, state: AgentsSettingsState, title: String?, footer: String?,
                    extra: [Settings.Row] = [], icon: ((DewConnect.Agent) -> NSView)? = nil,
                    navigate: @escaping (PreferencesCategory) -> Void) -> Settings.Group {
    let ctx = env.context
    let connect = state.connect
    let allowed = ctx.boolPreference(.allowCommandLineControl)
    let permissions = (NSApp.delegate as? AppDelegate)?.agentPermissions
    let paused = permissions?.gate.paused == true
    if connect.isAvailable, !state.started {
      state.started = true
      Task { @MainActor in await connect.load() }
    }
    let checkAgain = Settings.SideButton(title: "Check again", id: "agents.refresh") {
      state.issue = nil
      Task { @MainActor in await connect.load() }
    }
    let found = connect.detectedAgents
    let active = connect.connectedAgents.count
    let complete = active > 0 && active == found.count
    let action = complete ? "Disconnect all" : active > 0 ? "Connect remaining" : "Connect all"
    var rows: [Settings.Row] = []
    if !connect.isAvailable {
      rows.append(Settings.Row(title: "Agent setup unavailable"))
    } else if connect.machine == nil || connect.isLoading {
      rows.append(Settings.Row(title: "Looking for agents", control: .spinner))
    } else if found.isEmpty {
      rows.append(Settings.Row(title: "No agents found", subtitle: "Open your agent once, then check again.",
                               control: .button(title: checkAgain.title, prominent: false, id: checkAgain.id, action: checkAgain.action),
                               frameID: "preferences.agents.found"))
    } else {
      let summary = active == 0 ? "Agents on this Mac" : "\(active) of \(found.count) agents connected"
      let note = connect.canInstallCommand ? "Connecting an agent also installs the Dew CLI." : "Agents ask before using a page."
      rows.append(Settings.Row(title: summary, subtitle: state.issue ?? note,
                               control: .button(title: action, prominent: !complete, id: complete ? "agents.disconnect" : "agents.connect") {
                                 guard !AgentInput.isActive else { return }
                                 state.issue = nil
                                 if complete {
                                   ctx.setBoolPreference(.allowCommandLineControl, false)
                                   for row in connect.rows where row.connected {
                                     if !connect.set(row, connected: false) { state.issue = "Some agents couldn’t be disconnected." }
                                   }
                                 } else if connect.connectAll(found) {
                                   if !paused { ctx.setBoolPreference(.allowCommandLineControl, true) }
                                 } else {
                                   state.issue = "Check the agent and Dew CLI details below."
                                 }
                               }, frameID: "preferences.agents.found", sideButton: checkAgain))
      for row in connect.rows {
        let line = connect.status(for: row) ?? (row.agents.count > 1 ? "Uses one shared skill" : nil)
        var item = Settings.Row(title: row.title, subtitle: line,
                                 control: .button(title: row.connected ? "Disconnect" : "Connect", prominent: false, id: "agents.\(row.id)") {
                                   guard !AgentInput.isActive else { return }
                                   state.issue = nil
                                   if connect.set(row, connected: !row.connected) {
                                     if !paused && (!row.connected || connect.connectedAgents.isEmpty) {
                                       ctx.setBoolPreference(.allowCommandLineControl, !row.connected)
                                     }
                                   } else {
                                     state.issue = "Check the agent and Dew CLI details below."
                                   }
                                 }, controlDisabled: row.problem != nil)
        if let icon {
          item.leadingIcons = row.agents.prefix(3).map { agent in { icon(agent) } }
        }
        rows.append(item)
      }
    }
    rows[0].searchTitle = AgentSwitchText.title
    if allowed || paused {
      rows.append(Settings.Row(title: allowed ? "Outside agent access" : "Outside agent access paused",
                               subtitle: allowed ? "Pause blocks agents from controlling Dew and keeps your setup." : "Resume to let agents control Dew again.",
                               control: .button(title: allowed ? "Pause" : "Resume", prominent: false, id: "agents.pause") {
                                 guard !AgentInput.isActive else { return }
                                 if allowed { permissions?.pauseInSettings() }
                                 ctx.setBoolPreference(.allowCommandLineControl, !allowed)
                               }))
    } else if connect.machine != nil, active > 0 || found.isEmpty || connect.commandReady || connect.pathLine != nil {
      rows.append(Settings.Row(title: "Outside agent access", subtitle: "Allow the Dew CLI and other tools to control Dew.",
                               control: .button(title: "Allow", prominent: false, id: "agents.allow") {
                                 guard !AgentInput.isActive else { return }
                                 ctx.setBoolPreference(.allowCommandLineControl, true)
                               }))
    }
    if connect.machine != nil, !connect.isLoading {
      var control: Settings.Control = .none
      if connect.canInstallCommand {
        control = .button(title: "Install", prominent: false, id: "dewConnectInstall") { connect.installCommand() }
      } else if let line = connect.pathLine {
        control = .button(title: "Copy command", prominent: false, id: "dewCopyPathLine") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(line, forType: .string)
        }
      }
      let detail = connect.commandReady ? "Installed" : connect.commandStatus
      rows.append(Settings.Row(title: "Dew CLI", subtitle: detail, control: control,
                               frameID: "preferences.agents.command", subtitleBesideTitle: true))
      // Plain copies of the skill the person changed: launches leave them, so Replace is here (`DewSkillCopies`).
      for copy in connect.editedCopies {
        rows.append(Settings.Row(title: connect.title(for: copy), subtitle: connect.subtitle(for: copy),
                                 control: .button(title: "Replace", prominent: false, id: "dewSkillReplace.\(connect.title(for: copy))") {
                                   connect.replace(copy)
                                 }))
      }
      if connect.rows.contains(where: { $0.kind == .skill }) {
        rows.append(Settings.Row(title: "MCP server for all agents", subtitle: connect.mcpNote,
                                 control: .toggle(id: "connect.mcp", disabled: false, disabledValue: false, get: { connect.mcpEverywhere },
                                                  set: { if !AgentInput.isActive { connect.setMCPEverywhere($0) } })))
      }
    }
    rows.append(Settings.Row(title: "Full access", subtitle: "Change settings, answer prompts, bypass warnings and read cookies.",
                             control: .toggle(id: "agentsFullAccess", disabled: false, disabledValue: false,
                                              get: { app.boolPreference(.agentsFullAccess) },
                                              set: { if !AgentInput.isActive { app.setBoolPreference(.agentsFullAccess, $0) } }),
                             subtitleBesideTitle: true))
    rows += extra
    // Only once an agent has asked; Dew Agent's answers with Allow agents off too (they stay whatever that says).
    if let grants = AgentGrantStore.current, !grants.grants.isEmpty, allowed || grants.hasDewAgentAnswers {
      rows.append(Settings.Row(title: "Agent access", subtitle: "Choose which sites each agent can use.",
                               control: .link(value: nil, id: "advanced.agentAccess") { navigate(.agentAccess) }))
    }
    return Settings.Group(title: title, footer: footer, rows: rows, bottom: 16)
  }
}
