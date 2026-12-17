import AppKit
import DewCore

/// `dew catalog` and `dew skill`: what agents learn about `dew` from the app itself (`DewCommands.catalog`).
extension DewCommands {
  /// `dew catalog`: always JSON, for `dew mcp`.
  func catalogOutput() throws -> Output {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(Self.catalog())
    let text = String(decoding: data, as: UTF8.self)
    return Output(text, data: (try? JSONSerialization.jsonObject(with: data)) ?? text)
  }

  /// Where `dew skill install` writes for tests, instead of the home folder.
  static var skillHomeOverride: URL?

  /// `dew skill` prints the skill; `skill install [claude | codex]… [--project] [--force]` writes it; `skill agents-md`
  /// prints the lines for an `AGENTS.md`.
  func skill(_ args: DewArguments) throws -> Output {
    let catalog = Self.catalog()
    let verb = args.positionals.first?.lowercased() ?? "print"
    switch verb {
    case "print", "show":
      return Output(DewAgentGuide.skill(catalog), data: ["skill": DewAgentGuide.skill(catalog)])
    case "agents-md", "agents", "agents.md":
      return Output(DewAgentGuide.agentsSnippet(catalog), data: ["text": DewAgentGuide.agentsSnippet(catalog)])
    case "install":
      let home = Self.skillHomeOverride ?? FileManager.default.homeDirectoryForCurrentUser
      var agents: [DewAgentGuide.Agent] = []
      for name in args.positionals.dropFirst() {
        guard let agent = DewAgentGuide.Agent(rawValue: name.lowercased()) ?? (name.lowercased() == "claude-code" ? .claude : nil) else {
          throw Failure("no agent \"\(name)\": claude or codex", code: 2)
        }
        if !agents.contains(agent) { agents.append(agent) }
      }
      if agents.isEmpty { agents = DewAgentGuide.agentsPresent(home: home) }
      let project = args.has("project") ? DewAgentGuide.projectRoot(from: cwd) : nil
      let text = DewAgentGuide.skill(catalog)
      let dew = Self.thisDew()
      var lines: [String] = [], written: [[String: Any]] = [], refused = false
      for agent in agents {
        let folder = DewAgentGuide.skillFolder(for: agent, home: home, project: project)
        let result: DewAgentGuide.InstallResult
        do { result = try DewAgentGuide.install(text, in: folder, force: args.has("force")) } catch {
          throw Failure("couldn't write \(folder.path): \(error.localizedDescription)")
        }
        let (what, file): (String, URL)
        switch result {
        case .wrote(let url): (what, file) = ("wrote", url)
        case .updated(let url): (what, file) = ("updated", url)
        case .unchanged(let url): (what, file) = ("already up to date", url)
        case .notOurs(let url): (what, file) = ("left alone (not Dew's; --force replaces it)", url); refused = true
        }
        // Recorded, so each launch keeps it current (`DewSkillCopies`).
        if result != .notOurs(file) { DewSkillCopies.record(folder, text: text, project: project != nil, dew: dew) }
        lines.append("\(agent.displayName): \(what) \(file.path)")
        written.append(["agent": agent.rawValue, "path": file.path, "result": what])
      }
      if refused { throw Failure(lines.joined(separator: "\n")) }
      lines.append("For a project's AGENTS.md: dew skill agents-md. For MCP clients: dew mcp --config.")
      return Output(lines.joined(separator: "\n"), data: written)
    default:
      throw Failure("no \"skill \(verb)\": print, install or agents-md", code: 2)
    }
  }
}
