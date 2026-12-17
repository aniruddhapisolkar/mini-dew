import AppKit
import DewCore

extension AppExtras {
  static var commandLineStart: (any CommandLineStartExtras)? { object as? any CommandLineStartExtras }
}

/// The private side's part as the `dew` command's socket starts (`AppDelegate.startCommandLineControl`): Dew Agent's and
/// outside agents' files, their asks in their chats, Connect and the agents' skill. Without it `dew` asks with the box
/// only.
@MainActor
protocol CommandLineStartExtras: AnyObject {
  /// The socket is starting: the agents' files in the open account's data folder (`dataDirectory`, read each time).
  func commandLineStarting(_ commands: DewCommands, services: AppServices, dataDirectory: @escaping () -> URL?, dataRoot: URL)
  /// After the window's first frame: agents' runs a restart cut off carry on.
  func commandLineStartedAfterShow(_ delegate: AppDelegate)
  /// An outside agent's ask in its session's chat in Agents (`AgentAsk.threadID`).
  func openThreadAsk(_ question: AgentAsk, permissions: AgentPermissions, app: AppState)
  func threadAskClosed(_ question: AgentAsk, app: AppState)
  /// Dew Agent's own ask in its chat while that's on screen (true), else the box.
  func placeAsk(_ question: AgentAsk, permissions: AgentPermissions, app: AppState,
                showBox: @escaping @MainActor () -> Void, hideBox: @escaping @MainActor () -> Void) -> Bool
  func askClosed(_ question: AgentAsk, app: AppState)
  /// The socket stopped (`dew` turned off).
  func commandLineStopped()
  /// Agent debugging was narrowed in Developer mode's switches: Dew's DevTools endpoint for agents closes.
  func agentDebugTurnedOff()
}
