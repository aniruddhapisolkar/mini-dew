import Foundation

/// Input that `dew ui` and `dew press` deliver to Dew's own windows (any caller's). While it's being handled, controls
/// that are the person's alone (auto mode's switches, Set Up's Apply, Help's Change) refuse it (`AgentInput.refused`).
///
/// What counts as the agent's, first that applies:
/// 1. The command's own code while it runs (`inCommand`: its task and the tasks it starts, until it ends): what it calls
///    and the events it sends.
/// 2. The event being handled (`handling`): the agent's when the command sent or posted it, the person's otherwise,
///    so the person's click goes through even while a command runs.
/// 3. Otherwise, while a command delivers and its input settles (`depth`): what a click does a beat later. Not while it
///    waits for the person (`outside`): their clicks then are theirs, even one whose action comes after its event.
@MainActor
public enum AgentInput {
  public static private(set) var depth = 0
  /// What a control refused while agent input was being handled, for the command to say.
  public static var refused: String?
  /// One command's run under `during`, as its task-local value (`command`). A task the command starts gets it too and
  /// may outlive it (Dew Agent's run after `dew ui key return` in its field): the command ending makes it not `live`, so such
  /// a task isn't the command's any more, and can't take it `outside`.
  @MainActor public final class Command {
    public fileprivate(set) var live = true
    /// Waiting for the person (`outside`): out of `depth` once, however many of its tasks wait.
    fileprivate var waiting = false
    /// A panel that would have taken the person's keyboard while Dew is behind, not opened (`refuseKeyboard`): unlike
    /// `refused`, the command fails with it (`PanelKeyboard.refusalExitCode`). This command's own, so another command
    /// running at the same time (Dew Agent beside an outside agent) doesn't fail with it.
    public fileprivate(set) var refusedKeyboard: String?
    /// An outside agent's input (`dew ui`, `dew press`, `dew run` from its shell or `dew mcp`), not Dew Agent's: what
    /// it runs in Dew is held to what outside agents may run (`CommandEnvironment.agentRefusal`).
    public let outsideAgent: Bool
    fileprivate init(outsideAgent: Bool) { self.outsideAgent = outsideAgent }
  }

  /// The commands running now, oldest first (`during`).
  private static var running: [Command] = []

  /// A panel refused for agent input (`PanelKeyboard.refuse`): the refusal goes to the command whose code asked
  /// (`command`), or, from work that follows a command's input (an update after its click), to the latest command
  /// delivering now (not waiting for the person). With none, nothing hears it.
  public static func refuseKeyboard(_ message: String) {
    let target = command.flatMap { $0.live ? $0 : nil } ?? running.last { !$0.waiting }
    target?.refusedKeyboard = message
  }

  @TaskLocal public static var command: Command?
  /// Code running for a command that's still running (`during`).
  public static var inCommand: Bool { command?.live == true }
  /// Whose the event being handled is (`handling`), if one is.
  public static private(set) var eventByAgent: Bool?

  public static var isActive: Bool {
    if inCommand { return true }
    if let eventByAgent { return eventByAgent }
    return depth > 0
  }

  /// Agent input is being handled now (`isActive`), and it's an outside agent's: the command's own code, else any
  /// outside agent's command delivering now (not waiting for the person). The person's own click or key meanwhile isn't.
  public static var outsideAgentActive: Bool {
    guard isActive else { return false }
    if let command, command.live { return command.outsideAgent }
    return running.contains { !$0.waiting && $0.outsideAgent }
  }

  /// Refuses a control that's the person's alone while agent input is being handled: says so for the command (`refused`)
  /// and answers true; false (go ahead) otherwise.
  public static func refuse(_ message: String) -> Bool {
    guard isActive else { return false }
    refused = message
    return true
  }

  /// Whether text marked as not the person's (another agent's, or what a field opened with) stays marked after the
  /// person's edit from `before` to `after`: yes while they only add to its end or take from it; no once
  /// they clear it or write over it.
  public static func keepsMark(_ marked: Bool, from before: String, to after: String) -> Bool {
    guard marked, !after.isEmpty else { return false }
    return after.hasPrefix(before) || before.hasPrefix(after)
  }

  public static func during<T>(outsideAgent: Bool = false, _ body: () async throws -> T) async rethrows -> T {
    let command = Command(outsideAgent: outsideAgent)
    depth += 1
    running.append(command)
    defer {
      command.live = false
      running.removeAll { $0 === command }
      // A task of its still waiting took it out of `depth` already, and won't put it back (`outside`).
      if !command.waiting { depth -= 1 }
    }
    return try await $command.withValue(command) { try await body() }
  }

  /// A command waiting (for the person to hand a page back): its input isn't being delivered meanwhile, so what happens
  /// in Dew then isn't marked as the agent's. Its own code stays marked (`inCommand`). Outside a running command, or
  /// already waiting in another of its tasks, just `body`. Only for a command that delivers nothing meanwhile: one task
  /// waiting takes the whole command out of `depth`.
  public static func outside<T>(_ body: () async throws -> T) async rethrows -> T {
    guard let command, command.live, !command.waiting else { return try await body() }
    command.waiting = true
    depth -= 1
    defer {
      command.waiting = false
      if command.live { depth += 1 }
    }
    return try await body()
  }

  /// An agent's click while Dew is behind another app must not bring its window in front of the person's work:
  /// AppKit orders the clicked window of an inactive app forward as it handles the press, without activating the app
  /// (`AgentClickNoRaise` stops that). The person's own click raises and activates as always. Asked while the event is
  /// handled (`handling`).
  public static func keepsWindowBehind(appIsActive: Bool) -> Bool {
    !appIsActive && isActive
  }

  /// Handles an event of the agent's (`byAgent`) or the person's: what it does is marked so, whatever a command is
  /// doing meanwhile (`isActive`).
  public static func handling<T>(byAgent: Bool, _ body: () throws -> T) rethrows -> T {
    let outer = eventByAgent
    eventByAgent = byAgent
    defer { eventByAgent = outer }
    return try body()
  }
}
