import Foundation
import Observation
import os

/// What an agent asks about: a page's site, for per-agent, per-site permissions.
public enum AgentSite {
  /// A page whose site can't be told (a blank page that won't say whose origin it has): asked about, never let through,
  /// and only ever allowed once (an "Always" would cover every such page later, one a bank opened included).
  public static let unloadedPage = "a page that hasn't loaded"

  /// An installed extension Dew knows by id: its name, and whether it's a password manager (`AgentDebugExtensions`).
  /// Set by the app (`ExtensionsSystem`); nil for an id it doesn't know.
  @MainActor public static var installedExtension: (String) -> (name: String, passwordManager: Bool, reachesOtherSites: Bool)? = { _ in nil }

  /// API permissions that reach nothing of the person's beyond the extension itself: its own storage, timers,
  /// notifications, menus, side panel, offscreen documents, and the like. Any other counts as reaching their sites or
  /// browsing (deny by default: `management`, `nativeMessaging`, `clipboardRead`, `downloads`, `identity`, `privacy`,
  /// `cookies`, `tabs`, `scripting`, `debugger`…).
  static let harmlessAPIs: Set<String> = ["storage", "unlimitedStorage", "alarms", "notifications", "contextMenus", "i18n", "sidePanel",
                                          "offscreen", "idle", "power", "tts", "fontSettings", "system.cpu", "system.memory",
                                          "system.display", "system.storage", "gcm", "background"]

  /// Whether an extension can reach the person's other sites (its own pages' card says so): a host
  /// permission or content script's match (its own `chrome-extension://` pages aside), any API permission but the
  /// harmless ones, or permissions Dew couldn't read (`known` false).
  public static func reachesOtherSites(apiPermissions: [String], hostPermissions: [String], known: Bool = true) -> Bool {
    guard known else { return true }
    return hostPermissions.contains { !$0.lowercased().hasPrefix("chrome-extension://") } || apiPermissions.contains { !harmlessAPIs.contains($0) }
  }

  /// Whether a site is an extension's own pages whose extension can reach the person's other sites (not a password
  /// manager's: its card says what it holds instead).
  @MainActor public static func reachesOtherSites(_ site: String) -> Bool {
    guard let id = extensionID(ofSite: site) else { return false }
    // One Dew doesn't know: what it reaches can't be told, so the card says it may.
    guard let installed = installedExtension(id) else { return true }
    return !installed.passwordManager && installed.reachesOtherSites
  }

  /// The extension whose own pages a site is (`chrome-extension://<id>`, as `site(of:)` gives it): its id.
  public static func extensionID(ofSite site: String) -> String? { ExtensionFrames.extensionID(of: site) }

  /// An extension's own pages as a site (`site(of:)` of any of them).
  public static func extensionSite(_ id: String) -> String { "chrome-extension://\(id.lowercased())" }

  /// What the person knows a site as, wherever Dew shows it (an agent's card, its steps, Settings › Agent access): an
  /// extension's own pages by the extension's name ("Bitwarden (browser extension)"), not its `chrome-extension://`
  /// address, "a browser extension" for one Dew doesn't know; any other site as it is.
  @MainActor public static func shown(_ site: String) -> String {
    guard let id = extensionID(ofSite: site) else { return site }
    return installedExtension(id).map { "\($0.name) (browser extension)" } ?? "a browser extension"
  }

  /// A site as an agent is told of it (a waiting notice, the questions `dew ui state` and `dew dialog` list): as `shown`,
  /// but a password manager is "a browser extension". Which manager the person uses is theirs, and the agent may never
  /// have reached its pages (a frame of it in a page asked); its card names it to the person.
  @MainActor public static func shownToAgents(_ site: String) -> String {
    isPasswordManager(site) ? "a browser extension" : shown(site)
  }

  /// A page's address as an agent's step shows it: an extension's page by the extension (`shown`), any other as it is.
  @MainActor public static func shownAddress(_ url: URL) -> String {
    ExtensionFrames.extensionID(of: url.absoluteString) != nil ? shown(url.absoluteString) : url.absoluteString
  }

  /// Whether a site is a password manager's own pages: its card says what that lets the agent see.
  @MainActor public static func isPasswordManager(_ site: String) -> Bool {
    extensionID(ofSite: site).flatMap { installedExtension($0)?.passwordManager } ?? false
  }

  /// The site of a page an agent wants to read or act on: the registrable domain for the web (`SiteMatching.site`:
  /// "github.com" for gist.github.com, http or https, any port), the host for an IP address or localhost, "files" for
  /// files on the Mac, "chrome://<page>" and the like for the engine's own pages (some show history or passwords), the
  /// shown page's for `view-source:` and `blob:`. Nil for a page with nothing of the person's in it: none loaded yet, a
  /// `data:` page, `about:blank` (one a site opened has that site's origin: `DewCommands.currentSite` asks the page).
  public static func site(of url: URL?) -> String? {
    guard let url, let scheme = url.scheme?.lowercased() else { return nil }
    switch scheme {
    case "http", "https":
      guard let host = url.host?.lowercased(), !host.isEmpty else { return scheme + ":" }
      // An IPv6 address is its own site, whole (`SiteMatching` would take its last group for a port).
      if host.contains(":") { return host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
      // A host the passwords' rule won't take (`*`, `%2A`) is still asked about, under its scheme, so it reads as an
      // address rather than a name.
      return SiteMatching.normalizedHost(host).map(SiteMatching.site(of:)) ?? "\(scheme)://\(host)"
    case "file":
      return "files"
    case "about", "data", "javascript":
      return nil
    case "blob", "filesystem", "view-source":
      // `blob:https://example.com/<id>` belongs to the page that made it; `view-source:https://…` shows that page's HTML.
      let inner = String(url.absoluteString.dropFirst(scheme.count + 1))
      return site(of: URL(string: inner)) ?? scheme + ":"
    default:
      guard let host = url.host?.lowercased(), !host.isEmpty else { return scheme + ":" }
      return "\(scheme)://\(host)"
    }
  }
}

/// One answer the person gave: an agent may (or may not) read and act on a site, or is allowed on every site, or use the
/// tools a site offers agents, for how long.
public struct AgentGrant: Codable, Hashable, Sendable, Identifiable {
  /// What the agent asked for. Each is asked about on its own: a control answer, every site's included, never covers a
  /// site's tools, nor a tools answer control.
  public enum Kind: String, Codable, Hashable, Sendable {
    /// Read the site's pages and click, type and run scripts in them.
    case control
    /// Use the tools the site offers agents itself (`dew tools`, WebMCP): the site describes and runs them.
    case tools
    /// Fully control one workspace through Chrome's DevTools protocol (`dew cdp`): any site in it, signed in as the
    /// person. `site` is `workspace(_:)` of its id, `title` its name when asked.
    case workspace
  }

  /// The `site` of a `.workspace` answer.
  public static func workspace(_ id: UUID) -> String { "workspace:\(id.uuidString)" }

  public enum Scope: Codable, Hashable, Sendable {
    /// Every run of this agent (by `AgentIdentity.key`), until revoked.
    case always
    /// While this agent process runs (`AgentIdentity.session`).
    case session(AgentSession)
    /// "Allow once" answered after the agent stopped waiting: its next command, if it comes before `until`.
    case once(AgentSession, until: Date)
  }

  public var agentKey: String
  public var agentName: String
  /// The site the answer is about; for one on every site, the site it was asked about.
  public var site: String
  public var scope: Scope
  public var allowed: Bool
  public var kind: Kind
  /// "Every site" on the question: allowed on every page, unloaded ones included, whatever `site` says. A flag of its
  /// own, so no page's site can ever stand for it. Only ever an allow, and only for control.
  public var everySite: Bool
  /// What the person saw it called: a workspace's name for `.workspace` (its id is `site`).
  public var title: String?
  public var created: Date
  /// Who signed the agent or app when it was answered (`AgentIdentity.signer`). Only said, in Settings, to tell apart two
  /// agents of the same name; what the answer applies to is `agentKey`, which is bound to the signer already.
  public var signer: CodeSigner?
  /// How `agentKey` was made: 1 before apps' keys were bound to their signers (an app's was its bundle id alone, which any
  /// app could say), 2 before agents found by their command's name were (their key was the agent's alone, which any
  /// program of that name had), `AgentGrant.currentKeyVersion` since. The store drops version-1 answers for apps, and
  /// for agents found only by their app, when it loads them (`isUnboundAnswer`), and holds older answers for commands
  /// until the agent takes them (`isLegacyCommandAnswer`, `AgentGrantStore.adoptLegacyAnswers`).
  public var keyVersion: Int

  public static let currentKeyVersion = 3

  public init(agentKey: String, agentName: String, site: String, scope: Scope, allowed: Bool, kind: Kind = .control,
              everySite: Bool = false, title: String? = nil, created: Date = Date(), signer: CodeSigner? = nil,
              keyVersion: Int = AgentGrant.currentKeyVersion) {
    self.agentKey = agentKey; self.agentName = agentName; self.site = site; self.scope = scope; self.allowed = allowed
    self.kind = kind; self.everySite = everySite && allowed && kind == .control; self.title = title; self.created = created
    self.signer = signer; self.keyVersion = keyVersion
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(agentKey: try c.decode(String.self, forKey: .agentKey), agentName: try c.decode(String.self, forKey: .agentName),
              site: try c.decode(String.self, forKey: .site), scope: try c.decode(Scope.self, forKey: .scope),
              allowed: try c.decode(Bool.self, forKey: .allowed),
              kind: try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .control,
              everySite: try c.decodeIfPresent(Bool.self, forKey: .everySite) ?? false,
              title: try c.decodeIfPresent(String.self, forKey: .title),
              created: try c.decode(Date.self, forKey: .created),
              signer: try c.decodeIfPresent(CodeSigner.self, forKey: .signer),
              keyVersion: try c.decodeIfPresent(Int.self, forKey: .keyVersion) ?? 1)
  }

  /// An answer given to an app by its bundle id alone, before keys were bound to signers: it may have been a copy's that
  /// said another app's id, so it goes. So does one given to an
  /// agent only ever found by its app (the Claude app's `claude`), whose key carries its signer's team now
  /// (`KnownAgent.key(signer:)`). Agents' answers under keys their commands still use (`claude-code`, `codex`) and apps
  /// known by their place (`app:/…`) mean what they did and stay.
  var isUnboundAnswer: Bool {
    guard keyVersion < 2 else { return false }
    return agentKey.hasPrefix("app:") && !agentKey.hasPrefix("app:/") || KnownAgent.appOnlyKeys.contains(agentKey)
  }

  /// An answer given to an agent found by its command's name before that was bound to who signed the command or where it
  /// runs from (`KnownAgent.commandKey`): under the agent's key alone (`claude-code`), which any program of that name
  /// had. No caller has that key now (but a run Dew started itself), so it applies to no one until the agent takes it.
  var isLegacyCommandAnswer: Bool { keyVersion < 3 && KnownAgent.commandKeys.contains(agentKey) }

  /// A held answer (`isLegacyCommandAnswer`) that no command can ever take: it lasts for good, and its agent has no team
  /// that signs it, so none of its commands is verified, and one that isn't takes only its own process's answers
  /// (`AgentGrantStore.adoptLegacyAnswers`). An agent with teams keeps its answers held for its signed command.
  var isUnclaimableLegacyAnswer: Bool {
    guard isLegacyCommandAnswer, case .always = scope else { return false }
    return KnownAgent.all.first { $0.key == agentKey }?.teams.isEmpty == true
  }

  /// What the answer covers, for the id and for one answer replacing another: every site, or one, or one's tools.
  var target: String {
    switch kind {
    case .tools: return "tools:\(site)"
    case .workspace: return site
    case .control: return everySite ? "every" : "site:\(site)"
    }
  }

  public var id: String {
    switch scope {
    case .always: return "\(agentKey)|\(target)|always"
    case .session(let s): return "\(agentKey)|\(target)|\(s.pid)@\(s.started)"
    case .once(let s, _): return "\(agentKey)|\(target)|once|\(s.pid)@\(s.started)"
    }
  }

  var session: AgentSession? {
    switch scope {
    case .always: return nil
    case .session(let s), .once(let s, _): return s
    }
  }

  /// Still in force: a session's process is still running, a once hasn't run out.
  func isCurrent(now: Date, isAlive: (AgentSession) -> Bool) -> Bool {
    switch scope {
    case .always: return true
    case .session(let s): return isAlive(s)
    case .once(let s, let until): return now < until && isAlive(s)
    }
  }

  func applies(to agent: AgentIdentity, site: String, kind: Kind) -> Bool {
    // Allowed on every site covers a workspace too: there's nothing more a workspace's pages could reach.
    let covers = self.kind == kind || everySite && allowed && kind == .workspace
    guard agentKey == agent.key, covers, everySite || self.site == site else { return false }
    return session.map { $0 == agent.session } ?? true
  }
}

/// What to do about an agent and a site.
public enum AgentAccess: Equatable, Sendable {
  case allowed
  /// Allowed by an "Allow once" given while nobody waited: it's used up.
  case allowedOnce(id: String)
  /// The person said no for this session.
  case denied
  case ask
}

/// The answers the person gave, kept in the profile (`agent-grants.json`): "Always" for good, "For this session" and
/// "Don't allow" until the agent's process ends (so a Dew relaunched under a running agent still knows), "Allow once"
/// given late for ten minutes. Settings › AI lists them and revokes them; nothing from `dew` adds one.
///
/// The file is sealed (`DewAgentAutoModeSeal`, beside it in `agent-grants.json.seal`), as auto mode is: another program can write the
/// file, not the token in the Keychain. Found changed, its allows go and its "Don't allow"s stay.
@MainActor
@Observable
public final class AgentGrantStore {
  /// Its file, in the data root (the Mac's: `AccountDataFolders.machineItems`).
  public nonisolated static let fileName = "agent-grants.json"
  /// The seal's purpose and its token's name (`DewAgentAutoModeSeal`): its own, so no other seal stands for it.
  public nonisolated static let sealName = (purpose: "dewAgentGrants", token: "agent-grants")

  /// The seal's file, beside it, and its token's file where the token isn't in the Keychain (dev copies, automated runs).
  public nonisolated static let sealFileNames: Set<String> = [fileName + ".seal", sealName.token + ".key"]
  nonisolated static func sealFile(for file: URL) -> URL { file.appendingPathExtension("seal") }
  /// The app's store, for Settings (`AppDelegate.startCommandLineControl` sets it).
  public static var current: AgentGrantStore?

  public private(set) var grants: [AgentGrant] = []
  @ObservationIgnored private let file: URL?
  /// The file's entries this build can't read (a newer Dew's kind or scope), as they were when it was read and found
  /// sealed: each save writes them back after its own, never what's on disk then, so nothing another program adds while
  /// Dew runs is sealed with Dew's answers.
  @ObservationIgnored private var kept: [JSONValue] = []
  @ObservationIgnored private let seal: DewAgentAutoModeSeal?
  @ObservationIgnored private let isAlive: (AgentSession) -> Bool
  @ObservationIgnored private let now: () -> Date

  /// `seal`: what seals the file (the app's always has one; nil only in tests).
  public init(file: URL?, seal: DewAgentAutoModeSeal? = nil, isAlive: @escaping (AgentSession) -> Bool, now: @escaping () -> Date = Date.init) {
    self.file = file
    self.seal = seal
    self.isAlive = isAlive
    self.now = now
    if let file {
      let data = try? Data(contentsOf: file)
      // Before answers were sealed: no seal beside the file and no token kept. What's there (or nothing) is taken as it
      // is, once: it's saved and sealed now, which keeps a token, so no later launch is a first one.
      var firstSeal = false
      var sealHolds = true
      if let seal {
        let stored = try? String(contentsOf: Self.sealFile(for: file), encoding: .utf8)
        firstSeal = stored == nil && !seal.hasToken
        if !firstSeal, let data { sealHolds = seal.holds(stored, for: data) }
      }
      var changed = firstSeal
      if let data {
        // A grant this build can't read (a newer Dew's kind or scope) is skipped here, and kept in the file (`kept`).
        if let entries = JSONValue.decode(EarlierNames.renamed(json: data, Self.renamedNames))?.array {
          let saved = entries.compactMap { KeptJSONFile.decodeEntry(AgentGrant.self, $0) }
          kept = entries.filter { KeptJSONFile.decodeEntry(AgentGrant.self, $0) == nil }
          grants = Self.lasting(saved.filter { !$0.isUnboundAnswer && !$0.isUnclaimableLegacyAnswer })
          let unclaimable = saved.filter(\.isUnclaimableLegacyAnswer)
          if !unclaimable.isEmpty {
            let agents = Set(unclaimable.map(\.agentKey)).sorted().joined(separator: ", ")
            Self.log.notice("""
              removed \(unclaimable.count, privacy: .public) agent answers from before commands were bound, which no command \
              can take (\(agents, privacy: .public))
              """)
          }
          changed = changed || grants != saved
          if !sealHolds {
            // Changed outside Dew: its "Don't allow"s stay, its allows go, those this build can't read too.
            NSLog("Dew: agent answers changed outside Dew: their allows are dropped")
            grants.removeAll { $0.allowed }
            kept.removeAll { $0["allowed"]?.bool != false }
            changed = true
          }
        } else {
          KeptJSONFile.setAside(file)
          changed = true
        }
      }
      if changed { save() }
    }
    prune()
  }

  /// Whether Dew Agent has answers kept here: Settings shows Agent access for them with Allow agents off too. They're Dew's
  /// own assistant's and stay whatever that switch says, so the person can always see and remove them.
  public var hasDewAgentAnswers: Bool { grants.contains { $0.agentKey == AgentIdentity.dewAgentKey } }

  /// A "Don't allow" for this session wins; then any allow in force for this agent and site (and kind), or for this
  /// agent on every site.
  /// A password manager's own pages (`AgentSite.isPasswordManager`) are never covered by an allow on every site: each
  /// asks on its own, with its card's line about logins.
  /// An agent Dew can't confirm is the one it's named as (`AgentIdentity.isUnverifiedAgent`) is never allowed on every
  /// site, whatever the file says.
  public func access(for agent: AgentIdentity, site: String, kind: AgentGrant.Kind = .control) -> AgentAccess {
    adoptLegacyAnswers(for: agent)
    let now = now()
    let noEverySite = AgentSite.isPasswordManager(site) || agent.isUnverifiedAgent
    let current = grants.filter {
      $0.applies(to: agent, site: site, kind: kind) && $0.isCurrent(now: now, isAlive: isAlive) && !(noEverySite && $0.everySite && $0.allowed)
    }
    if current.contains(where: { !$0.allowed }) { return .denied }
    if current.contains(where: { $0.allowed && !Self.isOnce($0) }) { return .allowed }
    if let once = current.first(where: { $0.allowed && Self.isOnce($0) }) { return .allowedOnce(id: once.id) }
    return .ask
  }

  /// The extensions among `ids` whose frames in a page (`ExtensionFrames`) this agent may use, where it may use the page:
  /// those whose own pages it's allowed on (`AgentSite.extensionSite`). Never by an "Allow once" (that was for one
  /// command on one of its pages), nor a password manager's by an allow on every site (`access`).
  public func extensionsAllowed(for agent: AgentIdentity, among ids: some Sequence<String>) -> Set<String> {
    Set(ids.filter { access(for: agent, site: AgentSite.extensionSite($0)) == .allowed })
  }

  /// Records the person's latest answer for this agent, site and session: it replaces what they said before (an earlier
  /// "Don't allow", a late "Allow once"). An allow on every site also takes back the agent's "Don't allow"s it covers
  /// (sites' and workspaces'): this session's, or every session's for an "Always".
  public func record(_ grant: AgentGrant, session: AgentSession) {
    grants.removeAll { $0.agentKey == grant.agentKey && $0.target == grant.target && ($0.session == nil || $0.session == session) }
    if grant.everySite {
      grants.removeAll { $0.agentKey == grant.agentKey && $0.kind != .tools && !$0.allowed && (grant.session == nil || $0.session == session) }
    }
    grants.append(grant)
    save(withdrawing: grant.agentKey, site: grant.site)
  }

  /// The answers given to this agent's command before it was told by who signed it (`AgentGrant.isLegacyCommandAnswer`),
  /// moved to its key the first time it asks:
  /// - a command signed by a team that signs that agent (`KnownAgent.isVerified(key:)`) takes them all, unasked;
  /// - any other (an npm install's script, say) takes only its own process's answers, "Don't allow"s included (they
  ///   were its already). The rest stay held for the agent signed by its own team: a command Dew can't confirm is
  ///   asked again about each site, so a program at another place named like it never gains an allow from before.
  public func adoptLegacyAnswers(for agent: AgentIdentity) {
    guard agent.kind == .agent, agent.sessionKind != .none, !agent.isUpdated, let base = KnownAgent.command(ofKey: agent.key)?.agent.key
    else { return }
    let legacy = grants.filter { $0.agentKey == base && $0.isLegacyCommandAnswer }
    let taken = KnownAgent.isVerified(key: agent.key) ? legacy : legacy.filter { $0.session == agent.session }
    guard !taken.isEmpty else { return }
    let ids = Set(taken.map(\.id))
    grants.removeAll { ids.contains($0.id) && $0.isLegacyCommandAnswer }
    for var grant in taken {
      grant.agentKey = agent.key
      grant.keyVersion = AgentGrant.currentKeyVersion
      grant.signer = agent.signer
      if !grants.contains(where: { $0.id == grant.id }) { grants.append(grant) }
    }
    save(withdrawing: base)
  }

  public func remove(id: String) {
    let removed = grants.filter { $0.id == id }
    grants.removeAll { $0.id == id }
    save(withdrawing: removed.first?.agentKey, site: removed.first?.site)
  }

  /// Revokes everything given to one agent.
  public func removeAll(agentKey: String) {
    grants.removeAll { $0.agentKey == agentKey }
    save(withdrawing: agentKey)
  }

  /// Answers no longer in force (the agent's process ended, a once ran out) go.
  public func prune() {
    let now = now()
    let before = grants.count
    grants.removeAll { !$0.isCurrent(now: now, isAlive: isAlive) }
    if grants.count != before { save() }
  }

  /// For Settings: by agent, then site (control before tools), every site first. A known agent goes by its current name
  /// (`KnownAgent.name(forKey:)`), any other as its app says, cleaned like a maker's name (`AgentIdentity.shown(name:)`),
  /// so "iTerm2\u{200B}" is iTerm2 too. Two agents of the same name in any case (an app and a copy that says its bundle
  /// id, an agent's app and its command) each say who signed them (`signedBy`): "iTerm2 (Jane Appleseed)",
  /// "iTerm2 (maker unknown: ~/Tools/iTerm.app)", "Claude Code (command line)". A name that's nothing once cleaned is its
  /// key, cleaned as a path is.
  public var byAgent: [(agentKey: String, agentName: String, grants: [AgentGrant])] {
    let groups = Dictionary(grouping: grants, by: \.agentKey)
    let named = groups.map { key, grants in
      let order = { (grant: AgentGrant) in (grant.everySite ? 0 : grant.kind == .workspace ? 1 : 2, grant.site, grant.kind == .tools ? 1 : 0, grant.created) }
      let latest = grants.max { $0.created < $1.created }
      let shown = AgentIdentity.shown(name: KnownAgent.name(forKey: key) ?? latest?.agentName ?? "")
      return (agentKey: key, agentName: shown.isEmpty ? AgentIdentity.shown(path: key) : shown, signer: latest?.signer, grants: grants.sorted { order($0) < order($1) })
    }
    let names = Dictionary(grouping: named, by: { $0.agentName.lowercased() })
    let labels = Dictionary(names.values.filter { $0.count > 1 }.flatMap { Self.signedBy($0.map { ($0.agentKey, $0.signer) }) },
                            uniquingKeysWith: { first, _ in first })
    return named.map { group in
      (group.agentKey, labels[group.agentKey].map { "\(group.agentName) (\($0))" } ?? group.agentName, group.grants)
    }
      .sorted { $0.agentName.localizedCaseInsensitiveCompare($1.agentName) == .orderedAscending }
  }

  /// What tells apart agents of the same name, by key: who signed each (`label(key:signer:)`). A developer's name is
  /// only what their certificate says (a free Apple Development one says anything), so it carries the team id, which
  /// Apple gives, when it could pass for another label of the same name: "iTerm2 (Jane Appleseed, ABCDE12345)" beside a
  /// copy whose certificate says Jane Appleseed too.
  static func signedBy(_ agents: [(key: String, signer: CodeSigner?)]) -> [(key: String, label: String)] {
    let plain = agents.map { (key: $0.key, signer: $0.signer, label: label(key: $0.key, signer: $0.signer)) }
    return plain.map { agent in
      guard case .developer(let team, _, _)? = agent.signer, !agent.label.withTeam else { return (agent.key, agent.label.text) }
      let copied = plain.contains { $0.key != agent.key && $0.label.text.lowercased() == agent.label.text.lowercased() }
      return (agent.key, copied ? "\(agent.label.text), \(team)" : agent.label.text)
    }
  }

  /// Who signed an agent, to tell it from another of the same name, and whether that says the team id already: the
  /// signer kept with its answers (every answer since keys were bound to signers keeps one), and an unsigned app's place.
  /// An agent found by its command's name goes by that name whoever signed the program, so it says so instead.
  /// `signedBy(_:)` adds the team id to two that are the same. A developer is named as their certificate says
  /// (`AgentIdentity.shown(name:)`), with their team id when that's nothing, could pass for one of the other labels
  /// ("command line", "part of macOS", "maker unknown…"), or has the commas or brackets that could make it pass for one
  /// with a team id.
  private static func label(key: String, signer: CodeSigner?) -> (text: String, withTeam: Bool) {
    if KnownAgent.all.contains(where: { $0.key == key }) || KnownAgent.isVerified(key: key) { return ("command line", false) }
    if let place = KnownAgent.place(ofKey: key) { return ("command line: " + AgentIdentity.shown(path: place), false) }
    switch signer {
    case .apple: return ("part of macOS", false)
    case .developer(let team, _, let name):
      let shown = name.map(AgentIdentity.shown(name:)) ?? ""
      let lowered = shown.lowercased()
      if shown.isEmpty { return (team, true) }
      let copies = ["command line", "part of macos"].contains(lowered) || lowered.hasPrefix("maker unknown")
        || shown.contains { ",()".contains($0) }
      return copies ? ("\(shown), \(team)", true) : (shown, false)
    case .unverified, .changed, nil:
      return (key.hasPrefix("app:/") ? "maker unknown: " + AgentIdentity.shown(path: String(key.dropFirst(4))) : "maker unknown", false)
    }
  }

  static func isOnce(_ grant: AgentGrant) -> Bool {
    if case .once = grant.scope { return true }
    return false
  }

  nonisolated static let log = Logger(subsystem: "com.dewbrowser.macos", category: "agents")

  /// Answers under keys as they're made now (`KnownAgent.lastingKey`): one saved with a Homebrew version in its command's
  /// place moves to the place without it, so the agent keeps it through `brew upgrade`. Of two that become one answer
  /// (two versions' Always for a site), the latest stays.
  static func lasting(_ grants: [AgentGrant]) -> [AgentGrant] {
    var byID: [String: Int] = [:]
    var result: [AgentGrant] = []
    for var grant in grants {
      grant.agentKey = KnownAgent.lastingKey(grant.agentKey)
      if let index = byID[grant.id] {
        if grant.created > result[index].created { result[index] = grant }
      } else {
        byID[grant.id] = result.count
        result.append(grant)
      }
    }
    return result
  }

  /// Dew Agent's answers from before its rename name it by its earlier key (`EarlierNames.agentID`, by digest).
  nonisolated static let renamedNames = [EarlierNames.agentID: AgentIdentity.dewAgentKey]

  /// The answers, then those in the file this build can't read (`KeptJSONFile`). Those are a newer Dew's, and kept
  /// for it, but not past what the person said here since: an answer for `agentKey` (on `site`, when given) that this
  /// build can't read goes with the one recorded or removed here, so access taken back here never comes back in a
  /// newer Dew.
  /// Then the bytes written are sealed (`writeSeal`).
  private func save(withdrawing agentKey: String? = nil, site: String? = nil) {
    guard let file else { return }
    if let agentKey {
      kept.removeAll { entry in
        guard let stored = entry["agentKey"]?.string else { return false }
        return stored == agentKey && (site == nil || entry["site"]?.string == site)
      }
    }
    do { writeSeal(try KeptJSONFile.writeList(grants, keeping: kept, to: file, permissions: 0o600), beside: file) } catch {
      NSLog("Dew: agent grants not saved: %@", String(describing: error))
    }
  }

  /// Seals `written`, the bytes Dew just wrote to `file`, never the file as it is on disk by then. When it can't (the
  /// Keychain won't take a token), a seal that never holds goes beside it: the file reads as changed outside Dew next
  /// launch, so its allows go rather than standing unsealed.
  private func writeSeal(_ written: Data, beside file: URL) {
    guard let seal else { return }
    let sealFile = Self.sealFile(for: file)
    let sealed = seal.seal(written) ?? "none"
    if sealed == "none" { NSLog("Dew: agent grants not sealed") }
    do {
      try Data(sealed.utf8).write(to: sealFile, options: .atomic)
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sealFile.path)
    } catch {
      NSLog("Dew: agent grants' seal not saved: %@", String(describing: error))
    }
  }
}
