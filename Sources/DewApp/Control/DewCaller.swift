import AppKit
import DewCore
import UserNotifications

/// Who a running `dew` command is from: its session, the agent the app recognized, and the
/// pages it has acted on so far (for the marker). One per command, reachable from anywhere in it (`DewCaller.current`).
@MainActor
final class DewCaller {
  @TaskLocal static var current: DewCaller?

  let command: String
  /// Its session: named (`--session`, `DEW_SESSION`), or the agent's automatic one (made when it first opens a page).
  var sessionID: UUID?
  /// The session's name, for `label`.
  var sessionTitle: String?
  /// The session's whole record (the private side's `session`).
  var sessionRecord: (any Sendable)?
  /// The color of the caller's marker, pointer and questions: its session's (`AgentSessionDetails`), else the app's
  /// accent.
  var color: AgentColor? { (sessionRecord as? any AgentSessionDetails)?.color }
  /// Its session's own name (`dew session start <name>`).
  var sessionName: String? { (sessionRecord as? any AgentSessionDetails)?.name }
  /// The session `DEW_SESSION` in the caller's environment names (not a `--session` argument): the only one a person
  /// hands over this way.
  var handedSession: UUID?
  /// `DEW_SESSION` as the caller's environment has it, unresolved.
  var environmentSession: String?
  /// The hub session's thread this command is counted as running in (`DewCommands.run(as:)`, `ensureAutomaticSession`).
  var countedIn: UUID?
  /// This command waits for the person's reply (`dew replies --wait`): it took itself out of the running count.
  var waitingForReply = false
  /// It changes the page it's given (`AgentPageCopy.acts`), and whether it may on the person's page (`--in-place`).
  var actsOnPage = false
  var inPlace = false
  /// The person's page it acted on through a copy (`DewCommands.ownCopy`), which its answer says.
  var copied: CopiedPage?
  struct CopiedPage {
    var source: UUID
    var copy: UUID
    var title: String
    var reused: Bool
    /// Made at the address the command loads (`navigate --tab`), which is there already.
    var opensAtItsAddress: Bool
  }
  /// The command this one runs inside (`dew batch`'s step), which may be the one counted in the thread.
  weak var enclosing: DewCaller?
  /// Who is connected, as the app decided from the socket's peer (`DewCommands.caller`).
  let identity: AgentIdentity?
  /// One run of one agent or app: its key and its process (pid and start time). None for a caller with nothing that
  /// lasts (`AgentIdentity.SessionKind.none`: an unknown program), which can't be told from the next one.
  var process: String? { identity.flatMap(Self.run) }
  var agentName: String? { identity?.name }
  /// The run Stop links to the sessions it uses: an agent's only. A person in a terminal using a session isn't stopped
  /// with it.
  var linkedProcess: String? { identity?.kind == .agent ? process : nil }
  var key: AgentCallerKey { AgentCallerKey(session: sessionID, identity: process) }
  /// The key the command started with, for the panel's count: an automatic session made partway doesn't change it.
  let startKey: AgentCallerKey
  /// Every key the caller answers to for Stop: its session's and its run's.
  var allKeys: Set<AgentCallerKey> {
    var keys: Set<AgentCallerKey> = [key]
    if let sessionID { keys.insert(.session(sessionID)) }
    if let process { keys.insert(.agent(process)) }
    return keys
  }
  /// The page whose script the command is evaluating now (`DewCommands.evaluate`): Stop ends that one. Not at other
  /// times: `Runtime.terminateExecution` ends the current or the next execution, which would be the page's own.
  private(set) var evaluating: (any BrowserHandle)?
  private var evaluations = 0
  /// Shown on the marker and in the panel.
  var label: String {
    if let title = sessionTitle { return title }
    guard let identity else { return "dew" }
    return identity.runTitle.map { "\(identity.name) · \($0)" } ?? identity.name
  }
  /// Dew Agent (or one of its chats) in this process, whatever session it runs in: its key is a session's when it has one,
  /// so its run decides.
  var isDewAgent: Bool { DewCaller.isDewAgent(key) || process.map { DewCaller.isDewAgent(.agent($0)) } == true }
  /// An agent (not a person at a terminal): its pages go to an automatic session.
  var getsAutomaticSession: Bool { identity?.kind == .agent && process != nil }

  /// A run inside the process (a Dew Agent chat) adds `~run` before the `#`: its own Stop, its process the same.
  nonisolated static func processKey(_ identity: AgentIdentity) -> String {
    let run = identity.run.map { "~\($0)" } ?? ""
    return "\(identity.key)\(run)#\(identity.session.pid)-\(Int(identity.session.started))"
  }

  /// Whether a Stop key is Dew Agent's in this process: Dew Agent itself or one of its chats.
  nonisolated static func isDewAgent(_ key: AgentCallerKey) -> Bool {
    guard case .agent(let process) = key else { return false }
    let dewAgent = processKey(.dewAgent)
    guard let mark = dewAgent.firstIndex(of: "#") else { return false }
    return process == dewAgent || (process.hasPrefix(dewAgent[..<mark] + "~") && process.hasSuffix(dewAgent[mark...]))
  }

  /// The caller's run, unless it has none: an unknown program gets no session, Stop or adoption of its own.
  nonisolated static func run(_ identity: AgentIdentity) -> String? {
    identity.sessionKind == .none ? nil : processKey(identity)
  }

  /// Whether the process a `processKey` names is still running (same pid, same start time).
  nonisolated static func isRunning(_ processKey: String) -> Bool {
    guard let mark = processKey.lastIndex(of: "#") else { return false }
    let parts = processKey[processKey.index(after: mark)...].split(separator: "-")
    guard parts.count == 2, let pid = Int32(parts[0]), let started = Int(parts[1]) else { return false }
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
    return abs(info.kp_proc.p_starttime.tv_sec - started) <= 1
  }
  private(set) var touched: [UUID] = []
  /// The pop-ups and Peeks it acted in (`--tab popup-<id>`), by their browser: their markers (`AgentPresence.popupMarks`).
  private(set) var touchedPopups: [BrowserID] = []

  init(command: String, sessionID: UUID? = nil, identity: AgentIdentity?) {
    self.command = command; self.sessionID = sessionID; self.identity = identity
    startKey = AgentCallerKey(session: sessionID, identity: identity.flatMap(Self.run))
  }

  func beginEvaluating(_ browser: any BrowserHandle) {
    evaluations += 1
    evaluating = browser
  }

  func endEvaluating() {
    evaluations -= 1
    if evaluations == 0 { evaluating = nil }
  }

  func touch(_ tabID: UUID) -> Bool {
    guard !touched.contains(tabID) else { return false }
    touched.append(tabID)
    return true
  }

  func touch(popup browser: BrowserID) -> Bool {
    guard !touchedPopups.contains(browser) else { return false }
    touchedPopups.append(browser)
    return true
  }
}

/// What the app's own code reads of a caller's session record (`DewCaller.color`, `sessionName`).
protocol AgentSessionDetails {
  var color: AgentColor { get }
  var name: String { get }
}
