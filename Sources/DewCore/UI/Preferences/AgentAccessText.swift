import Foundation

/// Settings › AI › Agent access' rows and words (`AgentAccessView` forwards to these).
@MainActor
public enum AgentAccessText {
  /// An agent's answers about one site, access and tools (or its every-site answer): one row, removed together.
  public struct Row: Identifiable {
    public var agentKey: String
    public var agentName: String
    public var title: String
    public var everySite: Bool
    public var grants: [AgentGrant]
    /// What it's about, as stored: the site, or the workspace's id (its `title` is how it's shown).
    public var key: String
    /// Stable for a site whatever it covers ("|" is in no agent key or site).
    public var id: String { "\(agentKey)|\(everySite ? "everySite" : key)" }
    /// The row's id for E2E: `agentGrant.<agent>.<site>`, or `.everySite`.
    public var elementID: String { "agentGrant.\(agentKey).\(everySite ? "everySite" : key)" }
  }

  /// Answers, in `AgentGrantStore.byAgent`'s order, as rows: an agent's access and tools answers about a site together.
  /// `names`: what each agent is called (`byAgent`'s, which say who signed agents of the same name), by key.
  public static func rows(_ grants: [AgentGrant], names: [String: String] = [:]) -> [Row] {
    var rows: [Row] = []
    for grant in grants {
      let row = Row(agentKey: grant.agentKey, agentName: names[grant.agentKey] ?? grant.agentName, title: title(grant),
                    everySite: grant.everySite, grants: [grant], key: grant.kind == .workspace ? title(grant) : grant.site)
      if let index = rows.firstIndex(where: { $0.id == row.id }) { rows[index].grants.append(grant) } else { rows.append(row) }
    }
    return rows
  }

  public static func title(_ grant: AgentGrant) -> String {
    if grant.kind == .workspace { return "Workspace “\(grant.title ?? "untitled")”" }
    return grant.everySite ? "Every site" : AgentSite.shown(grant.site)
  }

  /// How long an answer holds, when it's not for good: an answer that lasts is always an allow (Don't allow and Allow
  /// once last a session or a command), so "Always" says nothing and is left out. Every site goes by
  /// the same rule; what it means is said on the question, where it's chosen.
  public static func describe(_ grant: AgentGrant) -> String? {
    switch (grant.scope, grant.allowed) {
    case (.always, true): return nil
    case (.always, false): return "Not allowed"
    case (.session, true): return "This session"
    case (.session, false): return "Not allowed this session"
    case (.once, _): return "Next command only"
    }
  }

  /// What a row's answers cover, then how long they hold when not for good, a part of its own:
  /// "Access, Tools", "Access, Tools · This session"; answers that hold differently each say theirs, "Access · This
  /// session, Tools".
  public static func covers(_ grants: [AgentGrant]) -> String {
    let name = { (grant: AgentGrant) in
      switch grant.kind { case .tools: "Tools"; case .workspace: "Full control"; case .control: "Access" }
    }
    let limits = grants.map(describe)
    if Set(limits).count == 1 {
      return ([grants.map(name).joined(separator: ", ")] + [limits[0]].compactMap { $0 }).joined(separator: " · ")
    }
    return grants.map { ([name($0)] + [describe($0)].compactMap { $0 }).joined(separator: " · ") }.joined(separator: ", ")
  }

  /// A row's subtitle: the agent's name when the list shows every agent, then what its answers cover, as Data lists what
  /// a site keeps ("Codex · Access, Tools", "Codex · Access this session, Tools"; with one agent chosen, "Access, Tools").
  public static func subtitle(_ row: Row, showingAgent: Bool) -> String {
    [showingAgent ? row.agentName : nil, covers(row.grants)].compactMap { $0 }.joined(separator: " · ")
  }

  /// The button at the bottom: what's picked, else all answers (all of one agent's when one is chosen), search aside.
  public static func actionTitle(picked: Int, agentName: String?) -> String {
    if picked > 0 { return "Remove \(picked) \("answer".pluralize(count: picked))" }
    return agentName.map { "Remove \($0)'s answers" } ?? "Remove all answers"
  }

  /// The picked rows that still have answers, shown or not: a search that hides one doesn't drop it.
  public static func picked(_ ids: Set<String>, in store: AgentGrantStore?) -> [Row] {
    let groups = store?.byAgent ?? []
    return rows(groups.flatMap(\.grants), names: names(groups)).filter { ids.contains($0.id) }
  }

  public static func names(_ groups: [(agentKey: String, agentName: String, grants: [AgentGrant])]) -> [String: String] {
    Dictionary(groups.map { ($0.agentKey, $0.agentName) }, uniquingKeysWith: { first, _ in first })
  }

  /// The site's icon, as Data's rows have; a globe for every site.
  public static func icon(_ grant: AgentGrant) -> IconSpec {
    // Files, the engine's own pages and addresses (`AgentSite.site`) have no favicon to fetch.
    if grant.kind == .workspace { return .symbol("macwindow") }
    if !grant.everySite, AgentSite.extensionID(ofSite: grant.site) != nil { return .symbol("puzzlepiece.extension.fill") }
    guard !grant.everySite, grant.site.contains("."), !grant.site.contains(":"), let page = URL(string: "https://\(grant.site)") else {
      return .symbol("globe")
    }
    return .favicon(page: page, fallback: "globe")
  }
}

/// The switch that lets agents use Dew through the dew command, as the person finds it: "Let agents control Dew", in
/// Settings › AI, or in a build without AI in Settings › Advanced (`agentAccessHost`), under Outside agents.
public enum AgentSwitchText {
  public static let title = "Let agents control Dew"
  /// Where agents are connected or resumed.
  public static var place: String { "Settings › \(PreferencesCategory.agentAccessHost.name) › Outside agents" }
}
