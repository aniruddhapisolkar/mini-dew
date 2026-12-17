import AppKit
import DewCore

extension AppExtras {
  static var needsYouAgents: (any NeedsYouAgentExtras)? { object as? any NeedsYouAgentExtras }
}

/// The agents' side of the needs-you cards (`NeedsYou`): their asks (an outside agent's Dew ask in its chat and its own
/// prompt, Dew Agent's question and its held step, a T3 Code thread, another Mac's ask), the chats in Agents that
/// answer `dew ask-human`'s questions, and a running job's worker pages, whose site questions are held for the person
/// while no window shows them. Nil: no agents in the app, so the corner shows a site's waiting question, `dew
/// ask-human`'s questions, key requests and the password-manager ask only, and nothing is held.
@MainActor
protocol NeedsYouAgentExtras {
  /// The agents' asks live now, with where each is answered (`NeedsYou.liveAsks`); `seen` dates each by its id.
  func liveAsks(_ needsYou: NeedsYou, app: AppState, services: AppServices,
                seen: (String) -> Date) -> [(entry: NeedsYou.Entry, reach: NeedsYou.Reach)]
  /// Their ids only, read from their sources (`NeedsYou.askIDs`, watched for changes).
  func askIDs(_ needsYou: NeedsYou) -> [String]
  /// Asks with no card for a moment that haven't settled (Agent access's between chats): they keep their place and ✕.
  func openAskIDs(services: AppServices) -> Set<String>
  /// An agent's card answers its ask in place (`NeedsYou.answersInCard`).
  func answersInCard(_ entry: NeedsYou.Entry, needsYou: NeedsYou) -> Bool
  /// What an agent's card's answers are drawn from (the live ask behind it), so the column makes it again when that
  /// changes (`NeedsYouColumn.signature`).
  func cardSignature(_ entry: NeedsYou.Entry, needsYou: NeedsYou) -> [String]
  /// The answers under an agent's card (`NeedsYouBelow`), nil for any other.
  func cardContent(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) -> (any CornerPart)?
  /// Why an outside agent's prompt's answer didn't go, read live, for `entry`'s card; nil for any other card.
  func promptProblem(_ entry: NeedsYou.Entry, needsYou: NeedsYou) -> (@MainActor @Sendable () -> String?)?
  /// The chat in Agents holding `question`'s row, which answers it as its banner does.
  func answeringThread(_ question: AgentPresence.Question, app: AppState) -> UUID?
  /// That chat is on screen (`NeedsYou.pageAskOnScreen`).
  func chatIsOnScreen(_ thread: UUID, app: AppState) -> Bool
  /// Who asks, by name, and what it wants, on an outside agent's ask's corner card (`CornerPageCopy`).
  func agentName(_ ask: AgentAsk) -> String
  func cardNeed(_ ask: AgentAsk) -> String

  /// The running job `tab` is a worker's page of.
  func runningJobID(of tab: BrowserTab, services: AppServices) -> UUID?
  /// A running job's worker's page that no window shows.
  func isUnseenJobPage(_ tab: BrowserTab, services: AppServices) -> Bool
  /// The task the job's worker on `tab` is doing, for its card's line.
  func jobTask(of tab: BrowserTab, services: AppServices) -> String?
  /// Tells the worker whose page `tab` is what happened to its question.
  func tellWorker(of tab: BrowserTab, _ words: String, services: AppServices)
}
