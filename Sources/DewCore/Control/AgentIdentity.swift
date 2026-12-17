import Foundation

/// Who is on the other end of a `dew` connection: the agent behind the process that
/// connected (Claude Code, Codex, Cursor…), else the app that ran it (Terminal, iTerm2, VS Code…). Decided by the app from
/// the socket's peer and its parents (`AgentIdentity.resolve`); nothing the client says about itself counts.
public struct AgentIdentity: Sendable, Hashable, Codable {
  /// The names Dew gives an asker it couldn't name (`AgentPermissionModalView.asker` says them as a program).
  public static let unknownProgramName = "an unknown program"
  public static let unknownAppName = "an unknown app"

  public enum Kind: String, Sendable, Codable {
    /// A known agent: Claude Code, Codex, Gemini CLI, Cursor, the Claude app…
    case agent
    /// No agent found: the app it ran in (Terminal, iTerm2, VS Code, Dew itself in a test run).
    case app
    /// Neither: the outermost program found (tmux, sshd, cron…).
    case unknown
  }

  /// What the person sees: "Claude Code", "Codex", "Terminal", "tmux".
  public var name: String
  /// The same agent across runs, for grants that last: "cmd:claude-code@Q6L2SF6YDW", "claude@Q6L2SF6YDW",
  /// "app:com.apple.Terminal", "app:com.googlecode.iterm2@ABCDE12345", "app:/Users/me/Tools/Foo.app", "exe:tmux". An app's
  /// is its bundle id bound to who signed it (`appKey`), and so is an agent's found by its app (`KnownAgent.key(signer:)`);
  /// an agent found by its command's name is bound to who signed the command, or else to where it runs from
  /// (`KnownAgent.commandKey`).
  public var key: String
  /// Dew Agent's key (`dewAgent`): its answers in Agent access are filed under it.
  public static let dewAgentKey = "dewAgent"
  /// Dew Agent, Dew's own assistant (in Dew's own build), as a caller of Dew's commands. Asked about each site like any
  /// agent, with answers of its own in Agent access (key `dewAgent`), marked on the pages it acts on and stopped by Stop.
  /// Kind `app`, not `agent`: it works in the person's own workspace, so it gets no automatic session workspace
  /// (`DewCaller.getsAutomaticSession`). "This session" is Dew's own process: until Dew quits.
  public static func dewAgent(process: AgentSession) -> AgentIdentity {
    AgentIdentity(name: "Dew Agent", key: dewAgentKey, kind: .app, session: process, sessionKind: .own)
  }

  /// Dew Agent in this process (read once: the same pid and start time for as long as Dew runs).
  public static let dewAgent: AgentIdentity = {
    let pid = getpid()
    let started = LiveProcessTable().process(pid)?.started ?? Date().timeIntervalSince1970
    return dewAgent(process: AgentSession(pid: pid, started: started))
  }()

  public var kind: Kind
  /// The process whose lifetime is "this session" (`AgentSession`).
  public var session: AgentSession
  /// What that process is, for saying what "this session" means.
  public var sessionKind: SessionKind
  public var bundleIdentifier: String?
  /// Who signed the agent's or app's running code (`ProcessTable.signer(ofProcess:started:)`), which its key is bound to:
  /// unverified for an agent that's an interpreter's script (the interpreter's signature isn't the agent's). Nil in an
  /// identity saved before it was kept, or made up (Dew Agent, tests).
  public var signer: CodeSigner?
  /// One of several runs inside the same process, each stopped on its own: a Dew Agent chat. Its Stop, marker and row in the
  /// menu bar are its own (`DewCaller.processKey`); grants stay the agent's (`key`). Nil for an agent's own process.
  public var run: String?
  /// What the person sees of that run beside the agent's name, in the menu bar and on the marker ("Dew Agent · Shopping"):
  /// the chat's workspace. Not part of who it is: grants and Stop never read it.
  public var runTitle: String?
  /// "This session" is one run of a shortcut: Shortcuts runs each in a process of its own (`LiveProcessTable.shortcutsRunners`),
  /// which ends with the run. What the question says a session is (`AgentPermissionModalView.sessionText`).
  public var sessionIsShortcutRun: Bool {
    get { shortcutRun == true }
    set { shortcutRun = newValue ? true : nil }
  }
  /// Stored optional, so an identity saved before it existed still reads back (synthesized `Codable` requires every
  /// non-optional stored property's key, default value or not).
  private var shortcutRun: Bool?
  /// Found by its app (`KnownAgent.runsOthers`), in the agent's own program inside it: the ChatGPT app's `codex`, whose
  /// shells run its agent's commands. What runs under it is the agent's (`isAgentsOwnProcess`); "this session" is still
  /// what the app started, so its answers last as before. Stored optional, as `shortcutRun`.
  public var runsInAgentProgram: Bool {
    get { agentProgram == true }
    set { agentProgram = newValue ? true : nil }
  }
  private var agentProgram: Bool?

  public enum SessionKind: String, Sendable, Codable {
    /// The agent's own process: the session lasts until it quits.
    case own
    /// What an app started for it (a terminal's tab, an MCP server of the Claude app): until that closes.
    case started
    /// Nothing that lasts: a `dew` whose shell is gone (its parent is launchd). It can't be told apart from any other
    /// such program, so it gets no answer that outlives the question (`AgentPermissions.answer`).
    case none
  }

  public init(name: String, key: String, kind: Kind, session: AgentSession, sessionKind: SessionKind = .own,
              bundleIdentifier: String? = nil, signer: CodeSigner? = nil, run: String? = nil) {
    self.name = name; self.key = key; self.kind = kind; self.session = session; self.sessionKind = sessionKind
    self.bundleIdentifier = bundleIdentifier; self.signer = signer; self.run = run
  }
}

/// Who signed a process's running code: what an app's bundle id is bound to. Any
/// app can say any bundle id in its Info.plist; it can't sign as another developer.
public enum CodeSigner: Hashable, Codable, Sendable {
  /// macOS's own code (`anchor apple`): Terminal, Shortcuts, Script Editor. `identifier` is the code's signing identifier
  /// ("com.apple.Terminal").
  case apple(identifier: String)
  /// A certificate Apple issued to a developer team (`anchor apple generic`, with a team): Developer ID, the App Store
  /// (Apple's own App Store apps too, Xcode and Pages, each under a team), Apple Development. `identifier` is the code's
  /// signing identifier, `name` the developer the certificate names ("Jane Appleseed"), nil where it names none (the
  /// App Store's).
  case developer(team: String, identifier: String, name: String?)
  /// Ad hoc, self-signed, unsigned, invalid, or not checked (the process went).
  case unverified
  /// The app or command on disk isn't what's running any more (an update or `brew upgrade` replaced it while it ran): it
  /// can't be checked until it's reopened, so it's allowed once at most (`AgentQuestion.allowsLastingAnswers`).
  case changed

  public var team: String? {
    if case .developer(let team, _, _) = self { return team }
    return nil
  }

  /// The code's signing identifier, signed into it: unlike a bundle's Info.plist, it can't be said by a copy.
  public var identifier: String? {
    switch self {
    case .apple(let identifier), .developer(_, let identifier, _): return identifier
    case .unverified, .changed: return nil
    }
  }

  /// Whether another process of the same app is signed by the same maker: macOS's both, or the same team (helpers'
  /// identifiers vary: Cursor's Plugin helper is `com.github.Electron.helper`).
  func sameMaker(as other: CodeSigner) -> Bool {
    switch (self, other) {
    case (.apple, .apple): return true
    case (.developer(let team, _, _), .developer(let otherTeam, _, _)): return team == otherTeam
    default: return false
    }
  }

  /// Whether the signed code is the app with this bundle id: its signing identifier is the id, or under it (a helper's,
  /// "com.microsoft.VSCode.helper.plugin"). A signed program copied into another app's bundle keeps its own identifier,
  /// and isn't that app.
  public func signs(bundle id: String) -> Bool {
    guard let identifier else { return false }
    return identifier == id || identifier.hasPrefix(id + ".")
  }
}

/// One process, for as long as it lives: a pid alone can be reused, a pid and its start time can't.
public struct AgentSession: Sendable, Hashable, Codable {
  public var pid: Int32
  /// When the process started, in seconds since 1970 (microseconds kept).
  public var started: TimeInterval

  public init(pid: Int32, started: TimeInterval) { self.pid = pid; self.started = started }

  /// Whether this process is still running.
  public func isAlive(in table: some ProcessTable) -> Bool {
    guard let record = table.process(pid) else { return false }
    return abs(record.started - started) < 0.001
  }
}

/// A process as the parent walk sees it.
public struct ProcessRecord: Sendable, Hashable {
  public var pid: Int32
  public var parent: Int32
  /// Its executable's path. Empty when neither the kernel nor LaunchServices gave one (`LiveProcessTable.identify`): such
  /// a process can't be told by name, since its arguments are whatever it says.
  public var path: String
  /// Its arguments, `argv[0]` first (empty when they can't be read).
  public var arguments: [String]
  public var started: TimeInterval
  /// The app it runs as (`LiveProcessTable.app(containing:)`): a helper app inside `Cursor.app/Contents/Frameworks/…` is
  /// Cursor's; a tool an app carries (`Dew.app/Contents/Helpers/dew`) has none.
  public var app: AppBundle?
  /// The kernel's name for it (`p_name`, else `p_comm`): the name of the file it was started from, which `argv[0]` (`exec -a`) doesn't
  /// change and which stays when that file is deleted, as `path` doesn't. Empty when it can't be read.
  public var kernelName: String

  public struct AppBundle: Sendable, Hashable {
    public var path: String
    public var identifier: String?
    public var name: String
    /// A process that runs one piece of the app's work for it, not the app itself: a Shortcuts runner
    /// (`LiveProcessTable.shortcutsRunners`), whose session is that one run (`AgentIdentity.sessionIsShortcutRun`).
    public var isRunner = false
    public init(path: String, identifier: String?, name: String, isRunner: Bool = false) {
      self.path = path; self.identifier = identifier; self.name = name; self.isRunner = isRunner
    }
  }

  public init(pid: Int32, parent: Int32, path: String, arguments: [String] = [], started: TimeInterval, app: AppBundle? = nil,
              kernelName: String? = nil) {
    self.pid = pid; self.parent = parent; self.path = path; self.arguments = arguments; self.started = started; self.app = app
    self.kernelName = kernelName ?? (path as NSString).lastPathComponent
  }
}

/// The processes running now (`LiveProcessTable`), or a made-up table in tests.
public protocol ProcessTable: Sendable {
  func process(_ pid: Int32) -> ProcessRecord?
  /// Who signed a running process's code (`LiveProcessTable.signer(ofProcess:started:)`), for the process that started
  /// at `started` (the walk's record of it): another that has its pid since is unverified.
  func signer(ofProcess pid: Int32, started: TimeInterval) -> CodeSigner
  /// Where a path a process was given (an interpreter's script) is, links followed. Nil for a relative one: Dew can't
  /// tell where it is, so the caller gets no lasting answer.
  func realPath(_ path: String, of process: ProcessRecord) -> String?
}

extension ProcessTable {
  public func signer(ofProcess pid: Int32, started: TimeInterval) -> CodeSigner { .unverified }
  public func realPath(_ path: String, of process: ProcessRecord) -> String? {
    path.hasPrefix("/") ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : nil
  }
}

// MARK: - Known agents

/// Agents Dew knows by name. A process is one when its executable (or, run by an interpreter such as node, its script)
/// has one of `executables` as its name, when its path or script has one of `markers` in it, or when it's inside an app
/// with one of `bundleIdentifiers` that a developer signed as that app (`accepts`). Found by its app, its key carries the
/// signer's team (`key(signer:)`), as any app's does; found by its command, the command's signer's team or the place it
/// runs from (`commandKey`).
public struct KnownAgent: Sendable {
  /// The mark an agent's ask shows: a known agent's, picked by its key, never by a name an app
  /// or program gives itself (an unsigned "Claude Helper.app" would borrow Claude's). Nil for everything else.
  public static func logoAsset(for agent: AgentIdentity) -> String? {
    guard agent.kind == .agent else { return nil }
    // "claude@TEAMID" for an agent found by its app: the known agent's key before the signer.
    return DewExtras.core?.agentLogoTile(forCallerKey: agent.key)
  }

  public var key: String
  public var name: String
  var executables: [String] = []
  var markers: [String] = []
  var bundleIdentifiers: [String] = []
  /// An app that runs other programs for its agent (the Claude app's MCP servers, a shell in Cursor's terminal): what it
  /// started is the session, as for any app. Otherwise the agent's own process is.
  var runsOthers = false
  /// What it's called when found by its app, when that isn't `name`: the Codex app is ChatGPT since OpenAI folded ChatGPT
  /// into it (2026-07-09; its bundle id stayed `com.openai.codex`), while the `codex` command is still Codex.
  var appName: String?
  /// The teams that sign the agent's own command (`codesign -dv` of the vendors' macOS builds, 2026-12-04 and 2026-12-07):
  /// its command signed by one of them is the agent (`isVerified(key:)`), with answers that last and may cover every
  /// site. Empty where the command is a script or unsigned: such an agent is known by its place only.
  var teams: [String] = []

  public static let all: [KnownAgent] = [
    KnownAgent(key: "claude-code", name: "Claude Code", executables: ["claude"], markers: ["@anthropic-ai/claude-code", "/claude/versions/"],
               bundleIdentifiers: ["com.anthropic.claude-code"], teams: ["Q6L2SF6YDW"]),
    // npm's `codex` is a node script that runs OpenAI's signed native `codex`, below it: the native one is what's asked.
    KnownAgent(key: "codex", name: "Codex", executables: ["codex"], markers: ["@openai/codex"], bundleIdentifiers: ["com.openai.codex"],
               runsOthers: true, appName: "ChatGPT", teams: ["2DC432GLL2"]),
    KnownAgent(key: "gemini-cli", name: "Gemini CLI", executables: ["gemini"], markers: ["@google/gemini-cli"]),
    KnownAgent(key: "grok", name: "Grok Build", executables: ["grok"], markers: ["@xai-official/grok"], teams: ["5Y6N3AJ54S"]),
    KnownAgent(key: "cursor", name: "Cursor", executables: ["cursor-agent"], bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
               runsOthers: true),
    KnownAgent(key: "copilot", name: "GitHub Copilot", executables: ["copilot"], markers: ["@github/copilot"], teams: ["VEKTX9H2N7"]),
    // Homebrew's own formula is built from source, unsigned: known by its place.
    KnownAgent(key: "opencode", name: "OpenCode", executables: ["opencode"], markers: ["opencode-ai"], teams: ["5NZ4Q7NXJ4"]),
    KnownAgent(key: "amp", name: "Amp", executables: ["amp"], markers: ["@sourcegraph/amp"], teams: ["PZT9BJUAA5"]),
    KnownAgent(key: "aider", name: "Aider", executables: ["aider"], markers: ["aider-chat"]),
    // Goose's app is `com.electron.goose` since the project moved to the Linux Foundation; Block's older builds are
    // `com.block.goose`.
    KnownAgent(key: "goose", name: "Goose", executables: ["goose"], bundleIdentifiers: ["com.electron.goose", "com.block.goose"],
               runsOthers: true),
    KnownAgent(key: "qwen-code", name: "Qwen Code", executables: ["qwen"], markers: ["@qwen-code/qwen-code"]),
    KnownAgent(key: "cline", name: "Cline", executables: ["cline"]),
    KnownAgent(key: "droid", name: "Factory Droid", executables: ["droid"]),
    KnownAgent(key: "openclaw", name: "OpenClaw", executables: ["openclaw"], markers: ["openclaw"]),
    KnownAgent(key: "hermes-agent", name: "Hermes Agent", executables: ["hermes"], markers: ["hermes-agent"]),
    KnownAgent(key: "claude", name: "Claude", bundleIdentifiers: ["com.anthropic.claudefordesktop"], runsOthers: true),
    // The ChatGPT app from before OpenAI's new one (the Codex app, above) is ChatGPT Classic since 2026-07-09
    // (help.openai.com, "Moving to the new ChatGPT desktop app"); both can be installed.
    KnownAgent(key: "chatgpt", name: "ChatGPT Classic", bundleIdentifiers: ["com.openai.chat"], runsOthers: true),
    // Windsurf is Devin now (the name in its official download's Info.plist, 3.12.59, 2026-11); the key stays, so
    // answers given to it as Windsurf hold.
    KnownAgent(key: "windsurf", name: "Devin", bundleIdentifiers: ["com.exafunction.windsurf"], runsOthers: true),
    KnownAgent(key: "kiro", name: "Kiro", bundleIdentifiers: ["dev.kiro.desktop"], runsOthers: true),
  ]

  /// Programs that run a script named in their arguments: the script is what to look at.
  static let interpreters: Set<String> = ["node", "bun", "deno", "python", "ruby", "perl"]

  /// The script an interpreter runs: its first argument that isn't an option.
  static func script(of process: ProcessRecord) -> String? {
    let executable = ((process.path.isEmpty ? process.arguments.first ?? "" : process.path) as NSString).lastPathComponent.lowercased()
    // "python3.12" is python.
    guard interpreters.contains(String(executable.prefix { !$0.isNumber && $0 != "." })) else { return nil }
    return process.arguments.dropFirst().first { !$0.hasPrefix("-") }
  }

  /// Whether the app a process is in says it's this agent's (Claude Code's own `claude.app` in the Claude app's support
  /// folder, Cursor's helpers): only a claim, until `accepts` its signer.
  func claimsByApp(_ process: ProcessRecord) -> Bool {
    process.app?.identifier.map(bundleIdentifiers.contains) == true
  }

  /// Whether the process's app is this agent's in its signature too: a developer signed it as that app (its signing
  /// identifier is the app's id, or a helper's under it); never ad hoc, nor macOS's. Whichever developer it is: the key
  /// carries the team (`key(signer:)`), so the first one the person allows is the one its answers are for, and a copy
  /// another developer signed asks for itself.
  func accepts(_ signer: CodeSigner, for process: ProcessRecord) -> Bool {
    guard let id = process.app?.identifier, signer.team != nil else { return false }
    return signer.signs(bundle: id)
  }

  /// The key of this agent found by its app, signed by `signer` (`accepts`): `claude@Q6L2SF6YDW`.
  func key(signer: CodeSigner) -> String {
    signer.team.map { key + "@" + $0 } ?? key
  }

  /// The key of this agent found by its command's name, never `key` alone (any program could be called `claude`): bound to
  /// the team that signed the running program (`cmd:claude-code@Q6L2SF6YDW`), which an update keeps, or, for a program
  /// no team signed and an interpreter's script, to the real path it runs from (`cmd:claude-code@/opt/…/cli.js`).
  func commandKey(team: String) -> String { "cmd:\(key)@\(team)" }
  func commandKey(place: String) -> String { "cmd:\(key)@\(Self.escaped(place: Self.lastingPlace(place)))" }

  /// Homebrew's folders, where a formula or cask is kept under its version (`Cellar/aider/0.86.2/…`).
  static let homebrewRoots = ["/opt/homebrew/Cellar/", "/opt/homebrew/Caskroom/", "/usr/local/Cellar/", "/usr/local/Caskroom/"]

  /// Where a command runs from, as its key holds it: inside Homebrew, its path with the formula's or cask's version
  /// folder left empty (`/opt/homebrew/Cellar/aider/0.86.2/libexec/bin/aider` is
  /// `/opt/homebrew/Cellar/aider//libexec/bin/aider`), which `brew upgrade` keeps. Still the one program: never the rest
  /// of its folder, nor one at a place with no version folder (a resolved path has no empty folder). A folder that isn't
  /// a version (a conda cask's `base/`) and any other place stay as they are.
  static func lastingPlace(_ place: String) -> String {
    for root in homebrewRoots where place.hasPrefix(root) {
      let parts = place.dropFirst(root.count).split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3, !parts[0].isEmpty, !parts[2].isEmpty, isVersionFolder(parts[1]) else { return place }
      return root + parts[0] + "//" + parts[2]
    }
    return place
  }

  /// Homebrew's name for a version's folder: a version (`0.86.2`, `1.2.3_1`, `2025.1`), a cask's `latest`, or a
  /// formula built from its repository (`HEAD`, `HEAD-1a2b3c4`).
  static func isVersionFolder(_ name: Substring) -> Bool {
    name.first.map { ("0"..."9").contains($0) } == true || name == "latest" || name == "HEAD" || name.hasPrefix("HEAD-")
  }

  /// A key as `commandKey(place:)` makes it now: one saved with a Homebrew version in its place
  /// (`cmd:aider@/opt/homebrew/Cellar/aider/0.86.2/bin/aider`) without it (`cmd:aider@/opt/homebrew/Cellar/aider//bin/aider`).
  /// Any other key as it is.
  static func lastingKey(_ key: String) -> String {
    guard let command = command(ofKey: key), let place = place(ofKey: key) else { return key }
    return command.agent.commandKey(place: place)
  }

  /// A path as a key holds it: the characters keys are cut at (`~`, `#`, `|`) and anything hidden, percent-escaped.
  static func escaped(place: String) -> String {
    place.unicodeScalars.map { scalar in
      "%~#|".unicodeScalars.contains(scalar) || AgentIdentity.isHidden(scalar)
        ? String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined() : String(scalar)
    }.joined()
  }

  /// A known agent's key found by its command at `place` (`commandKey(place:)`); nil for an agent Dew doesn't know.
  public static func key(ofCommand agentKey: String, place: String) -> String? {
    all.first { $0.key == agentKey }?.commandKey(place: place)
  }

  /// The known agent a command key (`commandKey`) is, and what follows its `@`: a team or a place.
  static func command(ofKey key: String) -> (agent: KnownAgent, signedBy: String)? {
    guard key.hasPrefix("cmd:"), let at = key.firstIndex(of: "@") else { return nil }
    let base = key[key.index(key.startIndex, offsetBy: 4)..<at]
    guard let agent = all.first(where: { $0.key == base }) else { return nil }
    return (agent, String(key[key.index(after: at)...]))
  }

  /// Whether a key is a known agent's command signed by a team that signs it (`teams`).
  public static func isVerified(key: String) -> Bool {
    command(ofKey: key).map { $0.agent.teams.contains($0.signedBy) } ?? false
  }

  /// Where a command known by its place runs from (`commandKey(place:)`); nil for any other key.
  static func place(ofKey key: String) -> String? {
    guard let signedBy = command(ofKey: key)?.signedBy, signedBy.hasPrefix("/") else { return nil }
    return signedBy.removingPercentEncoding ?? signedBy
  }

  /// The known agent's own key in a caller's key, however it was found: "claude-code" for `cmd:claude-code@…`,
  /// `claude-code@TEAM` and `claude-code`. Nil for a key that isn't a known agent's.
  public static func agentKey(of key: String) -> String? {
    if let command = command(ofKey: key) { return command.agent.key }
    let base = String(key.prefix { $0 != "@" })
    return all.contains { $0.key == base } ? base : nil
  }

  /// What it's called when found by its app (`appName`), else by its program.
  var nameByApp: String { appName ?? name }

  /// What the answers under an agent's key are listed as now: a known agent's current name, so a rename (Windsurf's to
  /// Devin) reaches answers given before it. Nil for any other key (an app's, a program's).
  static func name(forKey key: String) -> String? {
    if let agent = all.first(where: { $0.key == key }) ?? command(ofKey: key)?.agent { return agent.name }
    guard let at = key.firstIndex(of: "@"), let agent = all.first(where: { $0.key == key[..<at] }), !agent.bundleIdentifiers.isEmpty
    else { return nil }
    return agent.nameByApp
  }

  /// Agents only ever found by their app (the Claude app, ChatGPT): their keys always carry a team now, so an answer under
  /// the bare key is from before (`AgentGrant.isUnboundAnswer`).
  static let appOnlyKeys: Set<String> = Set(all.filter { $0.executables.isEmpty && $0.markers.isEmpty }.map(\.key))

  /// Agents found by their command's name: their answers under the bare key are from before commands were bound to who
  /// signed them (`AgentGrant.isLegacyCommandAnswer`).
  static let commandKeys: Set<String> = Set(all.filter { !$0.executables.isEmpty || !$0.markers.isEmpty }.map(\.key))

  /// How a process is this agent by name: its own program, or the script an interpreter runs.
  enum Match: Equatable {
    case program
    case script(String)
  }

  /// By the program itself (its executable, never its `argv[0]`, which a program sets to anything: `exec -a`), or the
  /// script an interpreter runs.
  func match(_ process: ProcessRecord) -> Match? {
    // A process whose executable is unknown is matched by nothing it says about itself.
    guard !process.path.isEmpty else { return nil }
    // A versioned or per-platform build ("codex-aarch64-apple-darwin") counts, and npm's native `amp.exe`, a name it gives
    // on every system; text in other arguments (a prompt) doesn't.
    let named = { (file: String) in
      let name = file.hasSuffix(".exe") ? String(file.dropLast(4)) : file
      return executables.contains { name == $0 || name.hasPrefix($0 + "-") }
    }
    let marked = { (place: String) in markers.contains { place.lowercased().contains($0.lowercased()) } }
    if named((process.path as NSString).lastPathComponent.lowercased()) || marked(process.path) { return .program }
    guard let script = Self.script(of: process) else { return nil }
    return named((script as NSString).lastPathComponent.lowercased()) || marked(script) ? .script(script) : nil
  }

}

// MARK: - The parent walk

extension AgentIdentity {
  /// Programs that aren't an app or an agent but are worth naming when they're all there is.
  static let programNames: [String: String] = ["sshd": "SSH", "sshd-session": "SSH", "tmux": "tmux", "screen": "screen", "cron": "cron"]

  /// Works out who is behind `peer` (the process that connected): walks up its parents to the first known agent, else
  /// the first app, else names the outermost program. "This session" is the agent's process; for an app, the process it
  /// started (a terminal's tab, a mini-window's helper), so each terminal tab is a session of its own.
  public static func resolve(peer: Int32, in table: some ProcessTable) -> AgentIdentity {
    var chain: [ProcessRecord] = []
    var pid = peer
    var seen: Set<Int32> = []
    while pid > 1, chain.count < 64, seen.insert(pid).inserted, let record = table.process(pid) {
      chain.append(record)
      pid = record.parent
    }
    guard let first = chain.first else {
      return AgentIdentity(name: Self.unknownProgramName, key: "unknown", kind: .unknown, session: AgentSession(pid: peer, started: 0),
                           sessionKind: .none)
    }

    // Each process's signer is checked once per walk, and only where it counts.
    var signers: [Int32: CodeSigner] = [:]
    func signerOf(_ process: ProcessRecord) -> CodeSigner {
      if let known = signers[process.pid] { return known }
      let signer = table.signer(ofProcess: process.pid, started: process.started)
      signers[process.pid] = signer
      return signer
    }
    /// The signature of an app's run of processes in the chain from `index` up (a helper, then the app, as in a shell in
    /// Cursor's terminal): its outermost process's, when every process of the app below it is the same maker's too (any
    /// identifier: Cursor's Plugin helper is `com.github.Electron.helper`), and so is any other program from inside the
    /// app's bundle directly below them (the Claude app's `Contents/Helpers/disclaimer`, which starts its MCP servers),
    /// down to the first process outside the bundle. What a shell started below that is the person's or an agent's, even
    /// from inside the bundle: Cursor's bundled `node` is the Node.js Foundation's. One that isn't the maker's (an ad hoc
    /// program swapped into a copy of the app) makes the whole run unverified; one updated on disk, changed.
    func runSigner(from index: Int) -> (signer: CodeSigner, top: ProcessRecord) {
      let path = chain[index].app?.path
      let run = chain[index...].prefix { $0.app?.path == path }
      let top = run.last ?? chain[index]
      let signer = signerOf(top)
      let bundled = path.map { path in chain[..<index].reversed().prefix { $0.path.hasPrefix(path + "/") } } ?? []
      let below = (run.dropLast() + bundled).map(signerOf)
      if signer == .changed || below.contains(.changed) { return (.changed, top) }
      return (below.allSatisfy { $0.sameMaker(as: signer) } ? signer : .unverified, top)
    }
    /// An app whose claim to be an agent failed: none of its processes above is matched again, by its id or its name.
    var refused: String?

    for (index, process) in chain.enumerated() {
      // The `dew` tool is never the agent, whatever it calls itself (`exec -a claude dew …`).
      if index == 0, Self.isDewTool(process) { continue }
      // A process that can't be told (no path, no app: an agent whose running executable was deleted, by an update or an
      // `rm`) ends the walk. Going on would hand it its terminal's answers and session.
      if process.path.isEmpty && process.app == nil {
        return AgentIdentity(name: Self.unknownProgramName, key: "unknown", kind: .unknown, session: first.sessionValue, sessionKind: .none)
      }
      if let refused, process.app?.path == refused { continue }
      // An app's bundle id comes first: the Claude app's executable is named Claude, and isn't Claude Code. It counts only
      // when a developer signed it as that app, judged on the app's whole run in the chain (`runSigner`), and the key then
      // carries that developer's team. An app that says Claude's id unsigned, ad hoc or as macOS's own is an app (below),
      // not Claude, and isn't matched by its executable's name either (a copy of `claude.app` whose executable is `claude`).
      let claimed = KnownAgent.all.first { $0.claimsByApp(process) }
      var signer: CodeSigner?
      if let claimed {
        let run = runSigner(from: index)
        guard claimed.accepts(run.signer, for: run.top) else {
          refused = process.app?.path
          continue
        }
        signer = run.signer
      }
      let byApp = claimed
      let byName = byApp == nil ? KnownAgent.all.lazy.compactMap { agent in agent.match(process).map { (agent, $0) } }.first : nil
      guard let agent = byApp ?? byName?.0 else { continue }
      let runsOthers = byApp?.runsOthers == true
      let sessionProcess = runsOthers ? process.app.map { session(below: $0, from: index, in: chain) } ?? process : process
      var identity = AgentIdentity(name: byApp?.nameByApp ?? agent.name, key: signer.map(agent.key(signer:)) ?? agent.key, kind: .agent,
                                   session: sessionProcess.sessionValue,
                                   sessionKind: runsOthers && sessionProcess.pid != process.pid ? .started : .own,
                                   bundleIdentifier: process.app?.identifier, signer: signer ?? signerOf(process))
      // Found by its command's name, which any program can have: bound to who signed the program, or where it runs from.
      switch byName?.1 {
      case .program?:
        let own = signerOf(process)
        if let team = own.team, own != .changed, agent.teams.isEmpty || agent.teams.contains(team) {
          identity.key = agent.commandKey(team: team)
        } else {
          identity.key = agent.commandKey(place: process.path)
        }
      case .script(let script)?:
        // The interpreter's signature isn't the agent's: an npm install is `node` running Claude Code's script.
        identity.signer = .unverified
        if let place = table.realPath(script, of: process) {
          identity.key = agent.commandKey(place: place)
        } else {
          // Where it runs from can't be told: nothing that lasts.
          identity.key = agent.commandKey(place: script)
          identity.sessionKind = .none
        }
      case nil: break
      }
      // The agent's own program inside its app (the ChatGPT app's `codex`), by that agent's names alone: the Claude app's
      // `Claude` isn't Claude Code's `claude`.
      identity.runsInAgentProgram = runsOthers && byApp?.match(process) != nil
      return identity
    }

    if let index = chain.firstIndex(where: { $0.app != nil }), let app = chain[index].app {
      // A shortcut's run: the runner's own process (Run AppleScript sends from it), or what it started (Run Shell Script's
      // shell). Never the Shortcuts app above it, were it there: that would outlast the run.
      let sessionProcess = app.isRunner && index == 0 ? chain[index] : session(below: app, from: index, in: chain)
      let signer = runSigner(from: index).signer
      // Its name as the person reads it: any app names itself, with whatever characters it likes.
      let name = [app.name, ((app.path as NSString).lastPathComponent as NSString).deletingPathExtension].lazy
        .map(shown(name:)).first { !$0.isEmpty } ?? Self.unknownAppName
      var identity = AgentIdentity(name: name, key: appKey(app, signer: signer), kind: .app,
                                   session: sessionProcess.sessionValue, sessionKind: index > 0 ? .started : .own,
                                   bundleIdentifier: app.identifier, signer: signer)
      identity.sessionIsShortcutRun = app.isRunner
      return identity
    }

    let outermost = chain.last ?? first
    // Only the tool itself, its shell gone: nothing to name, and nothing that lasts.
    if chain.count == 1 {
      return AgentIdentity(name: Self.unknownProgramName, key: "unknown", kind: .unknown, session: first.sessionValue, sessionKind: .none)
    }
    // Named by its executable only: one whose executable is unknown isn't named by its arguments.
    let name = (outermost.path as NSString).lastPathComponent
    // tmux, screen, SSH and cron are worth naming and last; any other program at the top (an `sh -c` whose parent went)
    // is shared by every such chain: no session, and no lasting answer.
    return AgentIdentity(name: programNames[name] ?? (name.isEmpty ? Self.unknownProgramName : name), key: "exe:" + (name.isEmpty ? "unknown" : name),
                         kind: .unknown, session: outermost.sessionValue, sessionKind: programNames[name] != nil ? .own : .none,
                         signer: signerOf(outermost))
  }

  /// Who sent an Apple event (AppleScript's `execute` and `dew`): `resolve` from the
  /// sender's pid, except that an `osascript` an app started for the one script isn't "this session": Raycast, Alfred and
  /// Keyboard Maestro start one per script, so its answer would end with every run. The app's own process is the session
  /// then, as an app sending the event itself is. A terminal's `osascript` stays its tab's (`resolve`), an agent's its own.
  public static func resolve(appleEventSender pid: Int32, in table: some ProcessTable) -> AgentIdentity {
    var identity = resolve(peer: pid, in: table)
    guard identity.kind == .app, let sender = table.process(pid), (sender.path as NSString).lastPathComponent == "osascript"
    else { return identity }
    // Up to the app, through what it runs scripts from (Raycast's extensions run theirs from its own Node, outside
    // Raycast.app). A shell on the way is a terminal's tab, or a shell script's one run: that stays the session.
    var process = table.process(sender.parent)
    var seen: Set<Int32> = [pid]
    while let current = process, current.app == nil, current.pid > 1, seen.insert(current.pid).inserted {
      if isShell(current) { return identity }
      process = table.process(current.parent)
    }
    guard let first = process, let app = first.app else { return identity }
    // The app's outermost process (a helper's app above it is the same app). Not for a Shortcuts runner: its session is
    // its one run, never the Shortcuts app above it, as in `resolve(peer:)`.
    var top = first
    while !app.isRunner, let parent = table.process(top.parent), parent.app?.path == app.path, seen.insert(parent.pid).inserted {
      top = parent
    }
    identity.session = top.sessionValue
    identity.sessionKind = .own
    return identity
  }

  /// An app's key: its bundle id bound to who signed its running code, so a copy that says the id isn't the app and gets
  /// none of its answers. macOS's own apps keep the bare id
  /// (`app:com.apple.Terminal`); a developer's carry their team (`app:com.googlecode.iterm2@ABCDE12345`); an unsigned or
  /// ad hoc app, whose bundle id is only what its Info.plist says, is known by where it is (`app:/Users/me/Tools/Foo.app`),
  /// as an app with no id already was. Signed code whose signing identifier isn't the bundle's (someone's signed
  /// program copied into a bundle that says another id) goes by its own identifier: `app:codex-code-mode-host@2DC432GLL2`.
  public static func appKey(_ app: ProcessRecord.AppBundle, signer: CodeSigner) -> String {
    guard let id = app.identifier, let signed = signer.identifier else { return "app:" + app.path }
    // A Shortcuts runner was taken for Shortcuts by its own exact identifier already (`LiveProcessTable.shortcutsRunners`).
    let name = app.isRunner || signer.signs(bundle: id) ? id : signed
    return signer.team.map { "app:\(name)@\($0)" } ?? "app:" + name
  }

  /// An unsigned (or ad hoc) app, known by where it is (`appKey`); false for a signed app, an agent, or anything that
  /// isn't an app.
  public var isUnsignedApp: Bool { signer == .unverified && place != nil }

  /// An app or an agent's command replaced on disk since it opened (`CodeSigner.changed`): it can't be checked until it's
  /// reopened, so it's allowed once at most. Only those whose keys are bound to their signature: a program such as tmux
  /// goes by its name, and an agent's script by its place, so a `brew upgrade` under them changes nothing.
  public var isUpdated: Bool { (kind == .app || key.hasPrefix("cmd:")) && signer == .changed }

  /// An agent found by its command's name that Dew can't confirm is that agent: a script an interpreter runs, a program
  /// no team signed, or one signed by a team other than the agent's (`KnownAgent.isVerified(key:)`). Its card says so,
  /// and it's never allowed on every site (`AgentQuestion.allowsEverySite`, `AgentGrantStore.access`).
  public var isUnverifiedAgent: Bool { kind == .agent && key.hasPrefix("cmd:") && !KnownAgent.isVerified(key: key) }

  /// Where an unverified agent's command runs from (`KnownAgent.commandKey(place:)`), as the person reads it.
  public var commandPlace: String? { KnownAgent.place(ofKey: key).map(Self.shown(path:)) }

  /// A known agent found by its own process (Claude Code, the Codex CLI…), or by its app in the agent's own program there
  /// (`runsInAgentProgram`): whatever runs under it is the agent's, its shell's `dew` included. Not one found by an app
  /// that runs others with nothing of the agent's own between (`KnownAgent.runsOthers`: a shell in an editor's terminal,
  /// where the person types too, so the two can't be told apart), nor an app or a program.
  public var isAgentsOwnProcess: Bool { kind == .agent && (sessionKind == .own || runsInAgentProgram) }

  /// Where an app known by its place is (an unsigned or updated one: `appKey`), as the person reads it.
  public var place: String? {
    guard kind == .app, key.hasPrefix("app:/") else { return nil }
    return Self.shown(path: String(key.dropFirst(4)))
  }

  /// A path as the person reads it: the home folder as `~`, and anything that could hide or reorder what it says
  /// (`isHidden`, and the blank Braille pattern) shown as "?", since any app can choose its path.
  /// A Homebrew place's version folder, left empty in its key (`KnownAgent.lastingPlace`), reads as `…`
  /// (`/opt/homebrew/Cellar/aider/…/libexec/bin/aider`).
  public static func shown(path: String) -> String {
    var path = path
    if KnownAgent.homebrewRoots.contains(where: path.hasPrefix), let empty = path.range(of: "//") {
      path.replaceSubrange(empty, with: "/…/")
    }
    path = (path as NSString).abbreviatingWithTildeInPath
    return String(String.UnicodeScalarView(path.unicodeScalars.map { isHidden($0) || $0 == blank ? "?" : $0 }))
  }

  /// A name from a signature (a developer's certificate) as the person reads it: what `shown(path:)` hides is left out,
  /// the blank Braille pattern is a space, runs of spaces are one, and it's trimmed. A free Apple Development
  /// certificate carries any name its owner types.
  public static func shown(name: String) -> String {
    let visible = String(String.UnicodeScalarView(name.unicodeScalars.compactMap { isHidden($0) ? nil : $0 == blank ? " " : $0 }))
    return visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// A character that could hide or reorder what a path or name says: newlines, control and direction characters, and
  /// everything Unicode says draws nothing (zero-width ones, variation selectors, the combining grapheme joiner, Hangul
  /// fillers).
  static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isDefaultIgnorableCodePoint
      || [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
  }

  /// U+2800, a Braille pattern with no dots: a letter to Unicode, a space to the eye.
  static let blank: Unicode.Scalar = "\u{2800}"

  /// A shell, or the `login` a terminal starts each tab's shell with.
  static func isShell(_ process: ProcessRecord) -> Bool {
    let name = (process.path as NSString).lastPathComponent.lowercased()
    return ["login", "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "tmux", "screen"].contains(name)
  }

  /// The `dew` command line tool (by its executable, not by what it says its name is). One whose file is gone is known by
  /// the kernel's name for it: a `dew mcp` that the Claude app started with itself keeps running from the copy a Dew update
  /// then replaced, and has no path.
  static func isDewTool(_ process: ProcessRecord) -> Bool {
    (process.path.isEmpty ? process.kernelName : (process.path as NSString).lastPathComponent).lowercased() == "dew"
  }

  /// The process an app started on the way to the peer (the one just below the app's lowest process in the chain), or
  /// the app's own process when the peer is in the app.
  static func session(below app: ProcessRecord.AppBundle, from index: Int, in chain: [ProcessRecord]) -> ProcessRecord {
    index > 0 ? chain[index - 1] : chain[index...].prefix { $0.app?.path == app.path }.last ?? chain[index]
  }
}

extension ProcessRecord {
  var sessionValue: AgentSession { AgentSession(pid: pid, started: started) }
}
