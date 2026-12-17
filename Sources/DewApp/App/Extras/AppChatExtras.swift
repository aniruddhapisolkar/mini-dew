import AppKit
import DewCore

extension AppExtras {
  static var appChat: (any AppChatExtras)? { object as? any AppChatExtras }
}

/// Dew Agent's chat and the agents working in Dew, as the app's core reaches them (`AppState`, `AppEffects`,
/// `AppDelegate`): Ask Dew's entries, jobs' pages behind, the hub's New chat, Send to Agent, what other Macs send.
/// Without it there are no agents: nothing is asked, held or picked, and other Macs' words are refused.
@MainActor
protocol AppChatExtras: AnyObject {
  /// Dew Agent's commands (Ask Dew, Summarize, Translate, Set Up, …), and rewording a page with a prompt.
  func perform(_ action: AIAction, tabID: UUID?, in app: AppState)
  func reword(_ tabID: UUID?, prompt: String, in app: AppState)
  /// The window's panes were shown (`AppState.start`): one that opens on the hub gets its New chat.
  func windowStarted(_ app: AppState)
  /// Into the hub after a while away (`ActionEffects.hubEnteredAfterAway`).
  func hubEnteredAfterAway(_ hub: Workspace, in app: AppState)
  /// The workspace changed: a voice question recorded for Dew Agent stops in incognito; Ask Dew enters the new one.
  func workspaceSwitched(in app: AppState)
  /// Ask Dew was opened or toggled (`RightPanelState.onAssistantEntry`).
  func assistantEntry(in app: AppState)
  /// Keeps Ask Dew from auto-collapsing on page switches while `app` is recording voice for it or in Set Up with Dew.
  func holdsAskDewPanelOpen(in app: AppState) -> Bool
  /// Ask Dew auto-collapsed on a page or workspace switch: clears field focus so the new page or command bar takes it.
  func askDewPanelCollapsed(in app: AppState)
  /// Panes stopped drawing these threads' chats.
  func panesLeft(_ threads: Set<UUID>, in app: AppState)
  /// A running job's unseen page opened a pop-up: it becomes one of the job's pages instead of a card (true).
  func adoptJobPopup(_ popup: any BrowserHandle, from source: BrowserTab, in app: AppState) -> Bool
  /// A running job's unseen page asked something it can't have: turned down, its worker told (true). `personSignsIn`:
  /// a sign-in the person answers on that page themselves.
  func turnedDownForJob(_ tab: BrowserTab, _ what: String, personSignsIn: Bool, in app: AppState) -> Bool
  /// A running job's unseen page asked only to send notifications: left on the page, its worker told.
  func leftNotificationAsk(_ modal: ModalPresenter.Modal, on tab: BrowserTab, in app: AppState)
  /// What a restart would do to the agents at work (`AppState.agentsAtRestart`).
  func countAtRestart(_ agents: inout AgentsAtRestart, in app: AppState)
  /// Send to Agent's picking over a page (`hiding`: picking what to hide from agents).
  func startPick(_ tab: BrowserTab, hiding: Bool, in app: AppState)
  /// Send to Agent is picking in this window.
  func isPicking(in app: AppState) -> Bool
  /// Words another Mac sent to an agent here: a question for a Dew Agent thread, a reply to an outside agent's thread, an
  /// answer to a question an agent asks.
  func askFromAnotherMac(_ thread: AgentThread, _ event: AgentThreadEvent, still: @escaping @MainActor () -> Bool,
                         in app: AppState) async -> AgentDeliveryResult
  func outsideReplyFromAnotherMac(_ thread: AgentThread, _ event: AgentThreadEvent,
                                  still: @escaping @MainActor () -> Bool) async -> AgentDeliveryResult
  func answerFromAnotherMac(_ event: AgentThreadEvent) -> AgentDeliveryResult
  /// The commands are made (`AppDelegate.installCommandSystem`): Esc, Lazy Search and suggestions learn about agents.
  func commandsMade(_ env: CommandEnvironment, app: AppState)
  /// A page started loading a new document (Dew Agent's "Always" for the question asked from it).
  func documentLoadStarted(_ id: UUID, url: URL?, in app: AppState)
  /// A page an agent is acting on, or in an agent's session workspace: Hindsight doesn't keep it.
  func isAgentPage(_ tab: BrowserTab, dataDirectory: URL) -> Bool
  /// A thread's chat page's menu items (Archive, Delete Chat…).
  func threadMenuItems(threadID: UUID, app: AppState) -> [DewMenuItem]
  /// Quick's Organize (Dew Agent's proposals).
  func canOrganize(_ workspace: Workspace, in app: AppState) -> Bool
  func organize(_ workspace: Workspace, in app: AppState)
}

/// Set Up with Dew's preview sheet's model (`ModalPresenter.Modal.setupPreview`).
@MainActor
protocol SetupPreviewModal: AnyObject {
  var id: UUID { get }
  /// The sheet's id, the same in every window.
  var sheetID: String { get }
  /// The sheet closed without an answer.
  var onClose: () -> Void { get }
}
