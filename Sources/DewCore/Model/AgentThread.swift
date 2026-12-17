import Foundation

/// One agent conversation in the Agents workspace (the hub): Dew Agent
/// today, outside agents through `dew` later. Kept in the library (`BrowserLibrary.agentThreads`), one `agentThread` row
/// each, written in the same batches as its tab in the hub. Its chat draws in that tab
/// (`dew://agent-thread/<id>`, `DewPage.agentThread`), and its id is the chat's, so the tab's
/// address finds it again after a relaunch.
///
/// Where it was started (workspace, profile, surface) never changes: what it may read and act on is that workspace's.
/// Archiving is apart from working and needing the person: an archived thread can't be either.
public struct AgentThread: Identifiable, Equatable, Sendable {
  /// Whose thread it is. Unknown kinds (a newer Dew's) read as `.outside`.
  public enum Kind: String, Sendable {
    case dewAgent
    /// Claude Code, Codex, T3 Code… through `dew`.
    case outside

    /// Dew Agent's earlier id, stored and synced before sync format 2 (`EarlierNames.agentID`), reads as `.dewAgent`.
    public init?(rawValue: String) {
      switch rawValue {
      case "dewAgent": self = .dewAgent
      case "outside": self = .outside
      default:
        guard EarlierNames.matches(rawValue, EarlierNames.agentID) else { return nil }
        self = .dewAgent
      }
    }
  }

  /// Where it was started: a workspace's right panel, the hub itself, or an outside agent.
  public enum Surface: String, Sendable {
    case panel, hub, outside
  }

  /// What it's doing now. Only this Mac's run makes it `.working` or `.needsYou`: a relaunch never resumes one
  /// (`BrowserLibrary.settleInterruptedAgentThreads`).
  public enum State: String, Sendable {
    case idle, working, needsYou
  }

  /// The card a run is waiting on: its request and run ids, so a reply can be checked against the very request it
  /// answers, and its words for a notice.
  public struct PendingRequest: Codable, Equatable, Sendable {
    public var id: UUID
    public var runID: UUID?
    public var title: String

    public init(id: UUID, runID: UUID?, title: String) { self.id = id; self.runID = runID; self.title = title }
  }

  public let id: UUID
  public let kind: Kind
  /// "Dew Agent", "Claude Code".
  public var agentName: String
  /// Its words in the hub, without the agent's name (`displayTitle`): a provisional one from the first question until
  /// Dew Agent names it, or the person's own.
  public var title: String?
  public let sourceWorkspaceID: UUID?
  /// The source workspace's profile when it was started, Personal's id included (its pages keep these sign-ins).
  public let sourceProfileID: UUID?
  public let surface: Surface
  /// Its tab in the hub (the chat).
  public var tabID: UUID?
  /// Its folder in the hub, once it took an action or a second page (`BrowserActions.promoteAgentThread`).
  public var folderID: UUID?
  /// An outside agent's `dew session` and its conversation in its own app.
  public var sessionID: String?
  public var externalConversationID: String?
  /// The Mac running its work (`DewBackendConfig.deviceID`): pages stay on it.
  public var executionMacID: String?
  /// That Mac's name ("Ana's MacBook Air"), for "On <Mac name>" on the other Macs.
  public var executionMacName: String?
  /// Its source workspace was incognito when it started, or turned so since: it stays on this Mac for good,
  /// and what of it went up is taken back. Nil: not known (a thread kept before this was): it syncs only once its
  /// source is checked (`BrowserLibrary.agentThreadSyncs`).
  public var sourceIsPrivate: Bool?
  /// Another Mac's thread, shown here from the account's records: it runs there, so nothing here runs,
  /// settles or answers it; its middle is drawn from its events. This Mac's own, never synced.
  public var isRemote = false
  public let createdAt: Date
  /// The last answer or message in it, and the last thing that happened in it at all.
  public var lastMessageAt: Date?
  public var lastActivityAt: Date?
  /// When the person last read it (the unread dot).
  public var readAt: Date?
  /// When the person last used it: opened its chat (a click, its keys, a notification), or brought it back from
  /// Archived. With its transcript's activity, what the 7-day sweep measures; saved (`v20-agent-thread-used-at`), so a
  /// thread brought back isn't archived again by the next sweep.
  public var usedAt: Date?
  public var archivedAt: Date?
  public var state: State = .idle
  /// The run under way, if any.
  public var runID: UUID?
  public var pendingRequest: PendingRequest?
  /// The chat as the person saw it (JSON): restored when its tab or panel draws it again.
  public var transcript: String?
  /// Whose `title` is: the question's words until Dew Agent names it, Dew Agent's, or the person's (a person's rename always
  /// wins). Saved, so a restored thread the person named is never named again. Nil: a thread named before this was kept
  /// (its question's words).
  public var titleSource: TitleSource?
  /// A job's worker: the thread of the chat that leads its job. Workers go to the
  /// hub and make their folders there. Its folder is its task's, it acts only on that folder's pages for good, it never
  /// runs jobs of its own, and Hub New chat never takes it over. Saved on this Mac (`v27-agent-thread-lead`), not
  /// synced: another Mac only shows it.
  public var leadID: UUID?
  /// Goes up with every rename by the person (its chat's row, its folder): a name Dew Agent was asked for before it is
  /// dropped, even when the person renamed it back to the words it had. Not saved: no
  /// request outlives the process.
  public var renameRevision = 0

  public enum TitleSource: String, Sendable {
    case provisional, person
    case dewAgent

    /// Dew Agent's earlier id, stored and synced before sync format 2 (`EarlierNames.agentID`), reads as `.dewAgent`.
    public init?(rawValue: String) {
      switch rawValue {
      case "provisional": self = .provisional
      case "person": self = .person
      case "dewAgent": self = .dewAgent
      default:
        guard EarlierNames.matches(rawValue, EarlierNames.agentID) else { return nil }
        self = .dewAgent
      }
    }
  }

  /// Dew Agent may still name it: its words are the question's (or it has none).
  public var wantsDewAgentName: Bool { titleSource == nil || titleSource == .provisional }

  /// Dew's own agent's name; its threads saved before its rename have its earlier one (`EarlierNames.agentName`).
  public static let ownAgentName = "Dew Agent"
  /// `name` as Dew's own thread reads it now: its earlier name is Dew Agent's; any other as it is.
  public static func agentName(_ name: String, kind: Kind) -> String {
    kind == .dewAgent && isEarlierOwnAgentName(name) ? ownAgentName : name
  }

  /// Whether `name` is Dew Agent's name from before its rename (`EarlierNames.agentName`).
  public static func isEarlierOwnAgentName(_ name: String) -> Bool { EarlierNames.matches(name, EarlierNames.agentName) }

  public init(id: UUID = UUID(), kind: Kind = .dewAgent, agentName: String = ownAgentName, title: String? = nil, sourceWorkspaceID: UUID?,
              sourceProfileID: UUID?, surface: Surface, createdAt: Date = Date(), executionMacID: String? = nil,
              sourceIsPrivate: Bool? = nil) {
    self.id = id
    self.kind = kind
    // Dew's own threads saved (or synced from a Mac) before the assistant's rename carry its earlier name
    // (`EarlierNames.agentName`): they read as Dew Agent's.
    self.agentName = Self.agentName(agentName, kind: kind)
    self.title = title
    self.sourceWorkspaceID = sourceWorkspaceID
    self.sourceProfileID = sourceProfileID
    self.surface = surface
    self.createdAt = createdAt
    self.executionMacID = executionMacID
    self.sourceIsPrivate = sourceIsPrivate
  }

  /// Restored as saved (`SessionStore`), every field given.
  init(id: UUID, kind: Kind, agentName: String, title: String?, sourceWorkspaceID: UUID?, sourceProfileID: UUID?, surface: Surface,
       tabID: UUID?, folderID: UUID?, sessionID: String?, externalConversationID: String?, executionMacID: String?, createdAt: Date,
       lastMessageAt: Date?, lastActivityAt: Date?, readAt: Date?, archivedAt: Date?, state: State, runID: UUID?,
       pendingRequest: PendingRequest?, transcript: String?) {
    self.init(id: id, kind: kind, agentName: agentName, title: title, sourceWorkspaceID: sourceWorkspaceID, sourceProfileID: sourceProfileID,
              surface: surface, createdAt: createdAt, executionMacID: executionMacID)
    self.tabID = tabID
    self.folderID = folderID
    self.sessionID = sessionID
    self.externalConversationID = externalConversationID
    self.lastMessageAt = lastMessageAt
    self.lastActivityAt = lastActivityAt
    self.readAt = readAt
    self.archivedAt = archivedAt
    self.state = state
    self.runID = runID
    self.pendingRequest = pendingRequest
    self.transcript = transcript
  }

  /// Running now (and not waiting on the person): the hub's tile is lit while one is.
  public var isWorking: Bool { archivedAt == nil && state == .working }
  /// Waiting on the person (a card): the hub's tile shows ✋ while one is.
  public var needsYou: Bool { archivedAt == nil && state == .needsYou }

  /// Its tab's address in the hub.
  public var url: URL { DewPage.agentThreadURL(id) }

  /// Nothing has happened in it as saved (a hub's New chat never asked anything): Dew Agent's, with no transcript, message or
  /// activity, idle with no run or card, no pages of its own (its folder) and no name the person gave it. Archived is for
  /// chats something happened in: an empty one marked as done, archived by hand or reached by the sweep is deleted instead,
  /// unless its chat is live or a page opened under it (`BrowserActions.archiveAgentThreads`).
  public var isEmpty: Bool {
    // Another Mac's thread is that Mac's to throw away: deleting it here would retire it for the whole account (part 4).
    !isRemote && kind == .dewAgent && sessionID == nil && transcript == nil && lastMessageAt == nil && lastActivityAt == nil && state == .idle
      && runID == nil && pendingRequest == nil && folderID == nil && titleSource != .person
  }

  /// The hub's New chat before its first question (New chat is selected; the first question makes the chat and its
  /// row): a Dew Agent hub chat, no job's worker, nothing asked, said or done in
  /// it, no pages of its own, no name the person gave it, not archived. Its row shows from its first question
  /// (`SidebarRowsBuilder.hubBase`), and it doesn't go up to the account until then (`LiveAgentThreads`). Never another
  /// Mac's: its record leaves out what would tell (a job worker's lead, its folder), so it always keeps its row.
  public var isUnstartedHubChat: Bool {
    !isRemote && kind == .dewAgent && surface == .hub && leadID == nil && sessionID == nil && transcript == nil && lastMessageAt == nil
      && lastActivityAt == nil && state == .idle && runID == nil && pendingRequest == nil && folderID == nil
      && titleSource != .person && archivedAt == nil
  }

  // MARK: Archive

  /// Chats untouched this long archive themselves, never one that needs the person.
  public static let autoArchiveAge: TimeInterval = 7 * 24 * 60 * 60

  /// The last time the person or its transcript touched it: its last message or activity, the person's last use or read,
  /// its start.
  public var lastTouchedAt: Date { max(latestAt, usedAt ?? createdAt, readAt ?? createdAt) }

  /// The sweep archives it at `now`: kept in Chats, idle (never while it works or needs the person, nor with a run or a
  /// card left on it), and untouched for over `autoArchiveAge`.
  public func isDueForArchive(now: Date) -> Bool {
    archivedAt == nil && state == .idle && runID == nil && pendingRequest == nil
      && now.timeIntervalSince(lastTouchedAt) > Self.autoArchiveAge
  }

  /// When the sweep would archive it if nothing touches it before: nil while it's archived or not idle (a thread that
  /// works or waits is touched again when it stops, so its time starts over then).
  public var archiveDeadline: Date? {
    guard archivedAt == nil, state == .idle, runID == nil, pendingRequest == nil else { return nil }
    return lastTouchedAt.addingTimeInterval(Self.autoArchiveAge)
  }

  /// Its name in the hub: "Dew Agent · Fix login bug" (the agent's name, then three or four words), the agent's name alone
  /// until it has words. Its tab's title, and its folder's name once it has one.
  public var displayTitle: String { Self.displayTitle(agentName: agentName, title: title) }

  public static func displayTitle(agentName: String, title: String?) -> String {
    guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return agentName }
    return "\(agentName) · \(title)"
  }

  /// When something last happened in it: the hub's Chats and Working sort by it, newest first, whatever order its pages
  /// are in.
  public var latestAt: Date { max(createdAt, lastMessageAt ?? createdAt, lastActivityAt ?? createdAt) }

  /// An answer came since the person last read it, and it isn't working: its row's dot.
  public var isUnread: Bool {
    guard !isWorking, let message = lastMessageAt else { return false }
    return readAt.map { $0 < message } ?? true
  }

  /// Where its row is in the hub's sidebar: archived ones folded at the bottom, running ones in
  /// Working, the rest (done, idle, waiting on the person) in Chats.
  public var hubSection: AgentHubSection {
    if archivedAt != nil { return .archived }
    return state == .working ? .working : .chats
  }

  /// A name until Dew Agent gives it one: the question's first words, on one line, at most 40 characters.
  public static func provisionalTitle(_ question: String?) -> String? {
    let line = (question ?? "").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    guard !line.isEmpty else { return nil }
    return line.count > 40 ? String(line.prefix(39)) + "…" : line
  }
}

/// The hub's sidebar sections, top to bottom: Chats (threads not running), Working
/// (running now, in the lower part), Archived (folded at the very bottom, with a count).
public enum AgentHubSection: String, Sendable, CaseIterable {
  case chats, working, archived

  public var title: String {
    switch self {
    case .chats: return "Chats"
    case .working: return "Working"
    case .archived: return "Archived"
    }
  }
}
