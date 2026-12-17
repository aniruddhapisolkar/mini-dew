import AppKit
import DewCore

extension AppExtras {
  static var commandLine: (any CommandLineExtras)? { object as? any CommandLineExtras }
}

/// What an agent's pointer shows it doing on a page (`DewCommands.showTarget`).
enum AgentCursorKind: Equatable { case click, type, select, keys }

/// What the private side adds to `dew` (`DewCommands`): agents' sessions and their chats in Agents, Dew Agent's part in
/// commands, and the commands for agents in Dew (`session`, `say`, `replies`, `cdp`, `picked`, `reply`). Without it every
/// command runs for whoever runs it, on the pages in front; the marker, Stop, the agent's pointer, the person taking a
/// page over and questions to the person (`ask-human`, `dialog ask`) are the app's own.
@MainActor
protocol CommandLineExtras: AnyObject {
  /// Hooks the agent side needs on the app (`DewCommands.init`).
  func install(_ dew: DewCommands)
  /// `base` with the agents' commands added where they go.
  func commands(_ base: [DewCommands.Command]) -> [DewCommands.Command]
  /// Other names for the agents' commands (`sessions`, `ask`).
  var aliases: [String: String] { get }
  /// A line for `dew help` about agents.
  var helpLine: String? { get }

  // MARK: Who's calling

  /// The caller as Dew knows it (an agent run it started, say).
  func identity(for caller: AgentIdentity) -> AgentIdentity
  /// The command's caller with its session (`--session`, `DEW_SESSION`, the agent's automatic one).
  func caller(_ dew: DewCommands, for request: DewRequest, args: DewArguments, command: String) throws -> DewCaller
  /// Refuses a command from an agent the person stopped, or one that could answer a question open to the person.
  func admit(_ dew: DewCommands, _ caller: DewCaller, args: DewArguments) throws
  /// Runs a command as `caller`, under its marker and Stop.
  func run(_ dew: DewCommands, as caller: DewCaller, _ body: @escaping @MainActor () async -> DewResponse) async -> DewResponse
  /// The agent run a caller is, for hub sessions' ownership (`DewCommands.agentRun`).
  func agentRun(_ caller: DewCaller) -> String?
  /// Dew Agent's step a site's question holds up (`AgentQuestion.callID`).
  var currentDewAgentCall: String? { get }
  /// Dew Agent's own read of a page after a step is running: it never asks the person.
  var automaticRead: Bool { get }
  /// What Dew Agent hears when Dew's question about a site didn't allow its step; nil when it did.
  func dewAgentRefusal(_ outcome: AgentPermissions.Outcome, wants: String, site: String) -> DewCommands.Failure?

  // MARK: Sessions

  func sessionWorkspace(_ dew: DewCommands) -> Workspace?
  func sessionThread(_ dew: DewCommands) -> AgentThread?
  func sessionThreadPages(_ dew: DewCommands) -> [BrowserTab]?
  func sessionThreadPlacement(_ dew: DewCommands) -> DewCommands.ThreadPages?
  func sessionPage(_ dew: DewCommands, side: Bool) throws -> UUID?
  func showInSession(_ dew: DewCommands, _ tabID: UUID)
  func isOwnSessionPage(_ dew: DewCommands, _ tabID: UUID) -> Bool
  /// Takes the person to a hub session's own page in its chat (`dew go`): false when that isn't one.
  func goToSessionPage(_ dew: DewCommands, _ tabID: UUID) -> Bool
  func ensureAutomaticSession(_ dew: DewCommands) throws
  func noteSessionStep(_ dew: DewCommands, _ text: String)
  /// Where an agent's ask about a site goes: its hub session's chat (`DewCommands.askThread`).
  func askThread(_ dew: DewCommands) throws -> UUID?
  /// A page the command acts on gets the agent's marker; refused while a question to the person is open on it.
  func touchPage(_ dew: DewCommands, _ summary: TabSummary) throws
  func refuseOtherThreadsPage(_ dew: DewCommands, _ tabID: UUID) throws
  /// The page an agent's command that changes one of the person's pages acts on: its copy in the agent's chat.
  func ownCopy(_ dew: DewCommands, of summary: TabSummary, at address: URL?) throws -> TabSummary

  // MARK: The person

  /// The Dew Agent panel shows a passage of a page the person read (`DewCommands.personsReading`).
  func quotesReading(in state: AppState) -> Bool

  // MARK: Questions to the person

  /// The chat in Agents a question on `tabID` also goes to (a page of an outside agent's chat there).
  func questionThread(_ dew: DewCommands, _ tabID: UUID) -> UUID?
  /// Puts a question into that chat, and its answer once given.
  func noteThreadQuestion(_ dew: DewCommands, _ thread: UUID, questionID: UUID, message: String)
  func noteThreadAnswer(_ dew: DewCommands, _ thread: UUID, questionID: UUID, answer: AgentPresence.Answer)
}
