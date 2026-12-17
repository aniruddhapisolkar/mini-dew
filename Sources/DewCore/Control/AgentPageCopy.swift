import Foundation

/// Where an agent's command acts: by default in Agents, on copies of the person's open pages. A recognized agent
/// reads the person's pages as they are, but a command that would change one acts on a copy of it in the agent's
/// chat's folder in Agents, made the first time, unless it passes `--in-place`.
public enum AgentPageCopy {
  /// The switch that acts on the person's page itself.
  public static let inPlaceOption = "in-place"

  /// Commands that change the page they're given: everything that clicks, types, scrolls, runs script, loads or closes.
  /// Reading (`snapshot`, `text`, `html`, `elements`, `screenshot`, `tab`, `wait`, `console`, `network`) isn't here, nor
  /// what speaks to the person about their page (`ask-human`, `point`, `picked`), nor what answers a question only that
  /// page has (`dialog`), nor Dew's own commands (`run`, `go`, `tab rename`/`move`), which act on the browser, not the page.
  /// `press` is here for keys Dew doesn't use, which go to the page (`dew key`); its Dew shortcuts run Dew's commands.
  public static let actingCommands: Set<String> = ["click", "select", "type", "key", "press", "scroll", "js", "navigate", "back",
                                                   "forward", "reload", "close"]

  /// Whether `command` with `args` changes the page it's given: an acting command, a page tool called (`tools call`), or
  /// logs read after a reload (`console --reload`, `network --reload`).
  public static func acts(_ command: String, _ args: DewArguments) -> Bool {
    if actingCommands.contains(command) { return true }
    switch command {
    case "tools": return args.positionals.first?.lowercased() == "call"
    case "console", "network": return args.has("reload")
    default: return false
    }
  }

  /// What Dew knows about the caller and the page a command was given.
  public struct Facts: Equatable, Sendable {
    /// A recognized agent's run, with no session or a session that's a chat in Agents: the only caller this applies to.
    /// A person's terminal, an unknown program, Dew Agent and a session from before the hub act as they always did.
    public var isAgent: Bool
    /// The command changes the page (`acts`).
    public var acts: Bool
    /// `--in-place`.
    public var inPlace: Bool
    /// The page is in the agent's own chat's folder in Agents.
    public var isOwnPage: Bool
    /// The page is in Agents (another chat's: those are refused, not copied).
    public var isInAgents: Bool
    /// The page is incognito: nothing of it goes into Agents.
    public var isPrivate: Bool
    /// The page has a website an agent may load (not a New Page, not one of Dew's pages hidden from agents).
    public var hasWebsite: Bool
    /// The command loads an address of its own in it (`navigate --tab`): its copy opens there, so a New Page counts too.
    public var loadsItsOwnAddress: Bool
    /// The agent's chat browses with the same sign-ins as the page. True while it has no chat yet: one made for the copy
    /// takes the page's.
    public var sameSignIns: Bool
    /// The agent has a copy of the page it may use again (`isSameDocument` on both sides).
    public var hasCopy: Bool

    public init(isAgent: Bool, acts: Bool, inPlace: Bool = false, isOwnPage: Bool = false, isInAgents: Bool = false,
                isPrivate: Bool = false, hasWebsite: Bool = true, loadsItsOwnAddress: Bool = false, sameSignIns: Bool = true,
                hasCopy: Bool = false) {
      self.isAgent = isAgent; self.acts = acts; self.inPlace = inPlace; self.isOwnPage = isOwnPage; self.isInAgents = isInAgents
      self.isPrivate = isPrivate; self.hasWebsite = hasWebsite; self.loadsItsOwnAddress = loadsItsOwnAddress; self.sameSignIns = sameSignIns
      self.hasCopy = hasCopy
    }
  }

  public enum Refusal: Equatable, Sendable {
    /// `close` on the person's page: a copy closed would be nothing.
    case closesPersonsPage
    /// An incognito page isn't copied into Agents.
    case privatePage
    /// The agent's chat signs in as another profile than the page.
    case otherSignIns
    /// `back` / `forward` on the person's page with no copy yet: a new copy has no history to go through.
    case noHistory(forward: Bool)
  }

  public enum Decision: Equatable, Sendable {
    /// The page itself, as before.
    case asIs
    /// A copy in the agent's chat's folder (the one it has of this page, else a new one).
    case copy
    case refuse(Refusal)
  }

  public static func decide(_ f: Facts, command: String) -> Decision {
    guard f.isAgent, f.acts, !f.inPlace, !f.isOwnPage, !f.isInAgents else { return .asIs }
    if command == "close" { return .refuse(.closesPersonsPage) }
    // Nothing to copy: the command meets the page as it is (a New Page has nothing to act on; a hidden page is refused).
    guard f.hasWebsite || f.loadsItsOwnAddress else { return .asIs }
    if f.isPrivate { return .refuse(.privatePage) }
    if f.hasCopy { return .copy }
    if command == "back" || command == "forward" { return .refuse(.noHistory(forward: command == "forward")) }
    // An address of its own is a fresh load in the chat, whatever sign-ins the person's page has.
    if !f.sameSignIns, !f.loadsItsOwnAddress { return .refuse(.otherSignIns) }
    return .copy
  }

  /// Whether two addresses are the same document for a copy kept of a page: all but the `#` fragment, the query included,
  /// since many sites keep which page it is there (`watch?v=`, `?q=`, `item?id=`). A copy is used again only while it and
  /// the person's page are still at the address it was made from; a needless new copy is cheap, acting on another
  /// document isn't.
  public static func isSameDocument(_ a: URL?, _ b: URL?) -> Bool {
    guard let a, let b else { return false }
    return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && a.port == b.port
      && (a.path.isEmpty ? "/" : a.path) == (b.path.isEmpty ? "/" : b.path) && a.query == b.query
  }

  /// What the command says beside its answer when it acted on a copy: which page (its number and id), where, that the
  /// person's page's id still names theirs, and how to act on theirs. `failed`: the command failed after the copy was made.
  public static func note(title: String, number: Int?, id: String, reused: Bool, failed: Bool) -> String {
    let page = (number.map { "page \($0), " } ?? "") + "id \(id)"
    let what = reused ? "used your copy of \"\(title)\" in your chat in Agents (\(page))"
      : failed ? "made a copy of \"\(title)\" in your chat in Agents (\(page)) before this failed"
      : "copied \"\(title)\" into your chat in Agents (\(page)) and acted there"
    return "\(what). Your page commands go to it now; the person's page's id still reads theirs, so name yours (--tab \(id), "
      + "or no --tab) and look again before acting by number. The person's page is unchanged: pass --\(inPlaceOption) to act on "
      + "it instead, only if they asked you to work in it"
  }

  public static func refusal(_ refusal: Refusal, profile: String? = nil) -> String {
    switch refusal {
    case .closesPersonsPage:
      return "that's one of the person's pages, and dew close leaves theirs open: close your own (dew tabs lists them), or pass "
        + "--\(inPlaceOption) if the person asked you to close this one"
    case .privatePage:
      return "that page is incognito, so Dew doesn't copy it into your chat in Agents: open the address yourself (dew open), or "
        + "pass --\(inPlaceOption) if the person asked you to work in this page"
    case .noHistory(let forward):
      let way = forward ? "forward" : "back"
      return "that's one of the person's pages, and a copy of it in your chat in Agents would have no history to go \(way) in: "
        + "open the address you want with dew open, or pass --\(inPlaceOption) if the person asked you to go \(way) in their page"
    case .otherSignIns:
      return "your chat in Agents signs in as \(profile ?? "another profile"), not as that page does, so a copy there wouldn't be "
        + "signed in the same way: open the address yourself (dew open) if that's fine, or pass --\(inPlaceOption) if the person "
        + "asked you to work in this page"
    }
  }
}
