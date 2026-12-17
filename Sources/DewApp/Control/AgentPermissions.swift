import AppKit
import DewCore
import Observation
import UserNotifications

/// The person's answer to "Claude Code wants to control github.com".
enum AgentAnswer: String, CaseIterable {
  case once, session, always, deny
}

/// One open question to the person about an agent, and the commands waiting for its answer: about a site
/// (`AgentQuestion`), or about letting agents use Dew at all (`AgentSwitchQuestion`).
@MainActor
class AgentAsk: Identifiable {
  let id = UUID()
  let agent: AgentIdentity
  /// The asking session's thread in Agents: the ask is drawn in its chat there, not in the front window. Nil: the front
  /// window's dialog.
  let threadID: UUID?
  /// How it ended, for its thread's history: the person's answer in the button's words, or why it went without one.
  fileprivate(set) var ending: Ending?
  fileprivate var waiters: [UUID: CheckedContinuation<AgentPermissions.Outcome, Never>] = [:]
  /// Each waiting command's run (`AgentIdentity.run`: a Dew Agent chat's id), in the order they came.
  fileprivate var waiterRuns: [(id: UUID, run: String?)] = []
  fileprivate var withdrawal: Task<Void, Never>?

  struct Ending: Equatable {
    let words: String
    let byPerson: Bool
  }

  init(agent: AgentIdentity, threadID: UUID? = nil) {
    self.agent = agent
    self.threadID = threadID
  }

  var isWaitedFor: Bool { !waiters.isEmpty }

  /// The runs of the commands waiting on it, first come first, each once.
  var waitingRuns: [String] {
    var seen = Set<String>()
    return waiterRuns.compactMap(\.run).filter { seen.insert($0).inserted }
  }
}

/// One open question about a site: an agent (in one session), a site and what for.
@MainActor
final class AgentQuestion: AgentAsk {
  let site: String
  let kind: AgentGrant.Kind
  /// What the person knows it as: a workspace's name for `.workspace` (`site` is its id).
  let title: String?
  /// Dew Agent's step it holds up (`CommandLineExtras.currentDewAgentCall`), for the chat's card: its row says
  /// "You replied instead".
  var callID: String?

  init(agent: AgentIdentity, site: String, kind: AgentGrant.Kind = .control, title: String? = nil, threadID: UUID? = nil) {
    self.site = site; self.kind = kind; self.title = title
    super.init(agent: agent, threadID: threadID)
  }

  /// "control github.com", "use tools from shop.example", "fully control “fix login”": the question's and the refusals' words.
  /// `toAgent`: as an agent is told of it, a password manager unnamed (`AgentSite.shownToAgents`).
  var wants: String { Self.wants(kind, site, title: title) }
  static func wants(_ kind: AgentGrant.Kind, _ site: String, title: String? = nil, toAgent: Bool = false) -> String {
    let named = toAgent ? AgentSite.shownToAgents(site) : AgentSite.shown(site)
    switch kind {
    case .tools: return "use tools from \(named)"
    case .workspace: return "fully control “\(title ?? "a workspace")”"
    case .control: return "control \(named)"
    }
  }

  /// Whether an answer may outlive the question ("For this session", "Always", a remembered "Don't allow"): not for a
  /// caller with no lasting process (`AgentIdentity.SessionKind.none`), nor an app or agent updated on disk since it
  /// opened, whose signature can't be checked (`CodeSigner.changed`), nor a page whose site can't be told.
  var allowsLastingAnswers: Bool { agent.sessionKind != .none && !agent.isUpdated && site != AgentSite.unloadedPage }

  /// Whether the person may allow the agent on every site from this question: where an answer may last, and only for
  /// "For this session" and "Always" (`AgentPermissionModalView`). Never for a site's tools.
  /// Not a password manager's pages: every site never covers them (`AgentGrantStore.access`). Nor an agent Dew can't
  /// confirm is the one it's named as (`AgentIdentity.isUnverifiedAgent`): it's asked about each site.
  var allowsEverySite: Bool {
    allowsLastingAnswers && kind == .control && !AgentSite.isPasswordManager(site) && !agent.isUnverifiedAgent
  }
}

/// "Let Claude Code use Dew?": asked while Settings › AI "Allow agents" is off
/// (`AgentSwitchGate`). There's one switch, so one such question at a time, whoever asks: it names the first.
@MainActor
final class AgentSwitchQuestion: AgentAsk {
  static func title(_ agent: AgentIdentity) -> String { "Let \(AgentPermissionModalView.asker(agent, startsSentence: false)) use Dew?" }
}

/// "Codex wants to send example.com a file": a `dew cdp` client handing a page local files
/// (`DOM.setFileInputFiles`, a drag's drop), asked every time. Allow covers that one command; nothing is remembered,
/// and a late answer does nothing: the card goes when its command stops waiting.
@MainActor
final class AgentFileQuestion: AgentAsk {
  /// The site the files would go to; nil for a page with none (`about:blank`, `data:`).
  let site: String?
  /// As the client named them: full paths.
  let files: [String]

  init(agent: AgentIdentity, site: String?, files: [String], threadID: UUID? = nil) {
    self.site = site; self.files = files
    super.init(agent: agent, threadID: threadID)
  }

  /// "a file to example.com", "3 files to this page": the card's and the refusals' words.
  static func what(_ count: Int, to site: String?) -> String {
    "\(count == 1 ? "a file" : "\(count) files") to \(site.map(AgentSite.shown) ?? "this page")"
  }

  var title: String { "\(AgentPermissionModalView.asker(agent)) wants to send \(site.map(AgentSite.shown) ?? "this page") \(files.count == 1 ? "a file" : "these files")" }

  /// "Send 1 file", "Send 3 files": the main button, and the person's answer in its thread's history.
  static func sendTitle(_ count: Int) -> String { count == 1 ? "Send 1 file" : "Send \(count) files" }
}

/// Per-agent, per-site permission for `dew`. Commands that read
/// or act on a page's content ask here first (`DewCommands.requireAgentAccess`); the first time an agent touches a site,
/// Dew asks the person in the main window (`AgentPermissionModalView`), with a notification and a Dock bounce when Dew is
/// in the background, and the command waits up to `waitLimit` for the answer.
@MainActor
@Observable
final class AgentPermissions {
  /// How long a command waits for the person. Under Claude Code's 2-minute default for a shell command, so the agent
  /// hears back, with a message, before its own limit stops the tool. Not Dew Agent, which runs in Dew (`isDewAgent`).
  static var waitLimit: TimeInterval = 60
  /// A question nobody waits for any more stays this long: agents with short limits (or a person away for a minute)
  /// can still get an answer, used when the agent tries again.
  static let openWithoutWaiters: TimeInterval = 120
  /// "Allow once" given after the agent stopped waiting: for its next command, within this.
  static let lateOnceLasts: TimeInterval = 600

  @ObservationIgnored let store: AgentGrantStore
  /// Off only in a test run set up to let agents in (`LaunchOptions.letsAgentsInUnasked`), so the suites' `dew` runs aren't
  /// asked about; `--agent-permissions=ask` turns it on there, and the permission E2E sets it for its tests. On in every
  /// other Dew, whatever its bundle id.
  @ObservationIgnored var asks: Bool
  /// Shows a question (the main window's question layer, or its thread's chat in Agents: `AgentAsk.threadID`) and takes
  /// it away (its `ending` set by then, for the thread's history).
  @ObservationIgnored var present: (AgentAsk) -> Void = { _ in }
  @ObservationIgnored var withdraw: (AgentAsk) -> Void = { _ in }
  /// Turns on Settings › AI "Allow agents" (the person allowed it from the question).
  @ObservationIgnored var turnOn: () -> Void = {}
  /// Whether a thread is there to ask in, kept and not archived: an ask for one that has gone
  /// is over before it opens, never a dialog in the front window instead.
  @ObservationIgnored var threadIsKept: (UUID) -> Bool = { _ in true }
  /// Whether to bounce the Dock and post a notification when Dew is in the background: the real app only, never a dev copy
  /// or a test run (`AppDelegate.startCommandLineControl`).
  @ObservationIgnored var drawsAttention = true

  private(set) var questions: [AgentQuestion] = []
  /// When a password manager's question last went: its card stays on screen a moment longer, sliding out.
  @ObservationIgnored private(set) var managerQuestionWent: Date?

  /// Whether a password manager's question card may be on screen: one is open, or one went within `lingering`.
  func showsManagerQuestion(lingering: TimeInterval, now: Date = Date()) -> Bool {
    questions.contains { AgentSite.isPasswordManager($0.site) } || managerQuestionWent.map { now.timeIntervalSince($0) < lingering } ?? false
  }
  /// "Let Claude Code use Dew?", while it's open.
  private(set) var switchQuestion: AgentSwitchQuestion?
  /// "Codex wants to send example.com a file", one per command waiting.
  private(set) var fileQuestions: [AgentFileQuestion] = []
  /// What a command gets while the switch is off, and the quiet after a Not now.
  @ObservationIgnored private(set) var gate = AgentSwitchGate()
  /// The Mac's settings, where the quiet after a Not now is kept across relaunches (`AgentSwitchGate.save(to:)`): read
  /// once set.
  @ObservationIgnored var gateDefaults: UserDefaults? {
    didSet { if let gateDefaults { gate = AgentSwitchGate(defaults: gateDefaults) } }
  }

  private func changeGate(_ change: (inout AgentSwitchGate) -> Void) {
    change(&gate)
    if let gateDefaults { gate.save(to: gateDefaults) }
  }

  init(store: AgentGrantStore, asks: Bool) {
    self.store = store
    self.asks = asks
  }

  var hasOpenQuestion: Bool { !questions.isEmpty || switchQuestion != nil || !fileQuestions.isEmpty }

  /// The asks open in a thread's chat, oldest first.
  func openAsks(in thread: UUID) -> [AgentAsk] {
    ((questions as [AgentAsk]) + fileQuestions).filter { $0.threadID == thread }
  }

  /// One open ask of a thread's, by its id (its `.prompt` row's request).
  func openAsk(id: UUID?, in thread: UUID) -> AgentAsk? {
    guard let id else { return nil }
    return openAsks(in: thread).first { $0.id == id }
  }

  /// What a thread's history and Needs you call an ask: what it wants, never which site or files (the history syncs;
  /// the live card shows the rest).
  static func historyTitle(_ ask: AgentAsk) -> String {
    let who = AgentPermissionModalView.asker(ask.agent)
    if let file = ask as? AgentFileQuestion { return "\(who) wants to send \(file.files.count == 1 ? "a file" : "\(file.files.count) files")" }
    guard let question = ask as? AgentQuestion else { return "\(who) wants to use Dew" }
    switch question.kind {
    case .control: return "\(who) wants to control a site"
    case .tools: return "\(who) wants to use a site's tools"
    case .workspace: return "\(who) wants to fully control this chat's pages"
    }
  }

  /// The account's data closes: every ask in a chat goes with it, unanswered (`AppDelegate.closeAccountData`).
  func accountClosing() {
    // A command still running asks no more in this account's chats: its ask is over before it opens.
    threadIsKept = { _ in false }
    threadsEnded(Set(((questions as [AgentAsk]) + fileQuestions).compactMap(\.threadID)))
  }

  /// The thread's asks go, unanswered (`DewCommands.threadsLeft`: archived or deleted): their commands are refused.
  func threadsEnded(_ ids: Set<UUID>) {
    for ask in (questions as [AgentAsk]) + fileQuestions where ask.threadID.map(ids.contains) == true {
      ask.ending = AgentAsk.Ending(words: "Closed", byPerson: false)
      settle(ask, .closed)
    }
  }

  /// Dew Agent, Dew's own assistant (any chat of it): its questions are asked in its chat when that's on screen, and wait as
  /// long as its run does. The time limits are for outside agents' tools.
  static func isDewAgent(_ agent: AgentIdentity) -> Bool { agent.key == AgentIdentity.dewAgentKey }

  enum Outcome: Equatable {
    case allowed
    case denied
    /// The question went without an answer (a click beside it, signing out): not allowed this time, nothing kept.
    case closed
    case unanswered
  }

  /// Whether `agent` may read and act on `site` (or use its tools): what the person said before, or asks now and waits.
  /// `notice` tells the tool what it's waiting for. `asksPerson` false: only what they said before; where that's nothing,
  /// closed with no question (Dew Agent's own read after a step, `CommandLineExtras.automaticRead`).
  func access(for agent: AgentIdentity, site: String, kind: AgentGrant.Kind = .control, title: String? = nil,
              thread: UUID? = nil, asksPerson: Bool = true, notice: (String) -> Void) async -> Outcome {
    // Off (a test run that lets agents in): a password manager's pages still ask.
    guard asks || AgentSite.isPasswordManager(site) else { return .allowed }
    switch store.access(for: agent, site: site, kind: kind) {
    case .allowed: return .allowed
    case .allowedOnce(let id):
      // An Allow once is for the agent's next command, not a read Dew makes by itself.
      if !asksPerson { return .closed }
      store.remove(id: id)
      return .allowed
    case .denied: return .denied
    case .ask: if !asksPerson { return .closed }
    }
    // Commands about the same agent, session and site share a question. Callers with no lasting process are one caller
    // per site to the person: a looping agent whose shell is gone doesn't stack card after card.
    if let thread, !threadIsKept(thread) { return .closed }
    // Asked in a thread's chat: that chat's alone (one process can work in two).
    let question = questions.first {
      $0.agent.key == agent.key && $0.site == site && $0.kind == kind && $0.threadID == thread
        && ($0.agent.session == agent.session || $0.agent.sessionKind == .none && agent.sessionKind == .none)
    } ?? open(agent, site, kind, title, thread)
    let limit = Self.isDewAgent(agent) ? "" : " (up to \(Int(Self.waitLimit)) s)"
    notice("waiting for the person to let \(agent.name) \(AgentQuestion.wants(kind, site, title: title, toAgent: true)): Dew is asking them\(limit)")
    return await wait(on: question, run: agent.run)
  }

  /// The person answered (the question's buttons, or its notification). `everySite`: "Every site" was chosen, for a
  /// "For this session" or "Always" (ignored for the others, and where the question doesn't offer it).
  func answer(_ question: AgentQuestion, _ answer: AgentAnswer, everySite: Bool = false) {
    guard questions.contains(where: { $0 === question }) else { return }
    record(answer, for: question.agent, site: question.site, kind: question.kind, title: question.title, everySite: everySite,
           allowsEverySite: question.allowsEverySite, lasts: question.allowsLastingAnswers, waitedFor: question.isWaitedFor)
    question.ending = AgentAsk.Ending(words: Self.answerWords(answer, question: question, everySite: everySite), byPerson: true)
    settle(question, answer == .deny ? .denied : .allowed)
    settleCovered()
  }

  /// Dew Agent's answer given on a files card that asked this question too (one card per site):
  /// kept as the box's would be, with no command waiting yet (so "once" is for the next one).
  func answerWithoutQuestion(_ answer: AgentAnswer, for agent: AgentIdentity, site: String, kind: AgentGrant.Kind = .control,
                             everySite: Bool = false) {
    let question = AgentQuestion(agent: agent, site: site, kind: kind)
    record(answer, for: agent, site: site, kind: kind, title: nil, everySite: everySite, allowsEverySite: question.allowsEverySite,
           lasts: question.allowsLastingAnswers, waitedFor: false)
    // A question open about it meanwhile (another step reading that site) is answered too.
    for open in questions where open.agent.key == agent.key && open.site == site && open.kind == kind {
      settle(open, answer == .deny ? .denied : .allowed)
    }
    settleCovered()
  }

  private func record(_ answer: AgentAnswer, for agent: AgentIdentity, site: String, kind: AgentGrant.Kind, title: String?,
                      everySite: Bool, allowsEverySite: Bool, lasts: Bool, waitedFor: Bool) {
    let everySite = everySite && allowsEverySite && (answer == .session || answer == .always)
    func grant(_ scope: AgentGrant.Scope, allowed: Bool = true) {
      store.record(AgentGrant(agentKey: agent.key, agentName: agent.name, site: site, scope: scope, allowed: allowed,
                              kind: kind, everySite: everySite, title: title, signer: agent.signer),
                   session: agent.session)
    }
    // A caller with no lasting process (`AgentIdentity.SessionKind.none`) gets no answer that outlives this question.
    switch answer {
    case .always: if lasts { grant(.always) }
    case .session: if lasts { grant(.session(agent.session)) }
    case .deny: if lasts { grant(.session(agent.session), allowed: false) }
    // The commands waiting now go ahead; with none waiting, the next one does.
    case .once: if lasts && !waitedFor { grant(.once(agent.session, until: Date().addingTimeInterval(Self.lateOnceLasts))) }
    }
  }

  /// Other questions an answer now covers (the same agent asking about another site, answered with every site) go.
  private func settleCovered() {
    for other in questions where store.access(for: other.agent, site: other.site, kind: other.kind) == .allowed {
      other.ending = AgentAsk.Ending(words: "Allowed by your earlier answer", byPerson: false)
      settle(other, .allowed)
    }
  }

  /// The question went without an answer (`ModalPresenter.answerDefault`): this time's commands are refused, and the
  /// next one asks again.
  func dismissed(_ question: AgentQuestion) {
    guard questions.contains(where: { $0 === question }) else { return }
    question.ending = AgentAsk.Ending(words: "Closed", byPerson: false)
    settle(question, .closed)
  }

  /// An answer in the words of the button the person pressed (the thread's history).
  static func answerWords(_ answer: AgentAnswer, question: AgentQuestion, everySite: Bool) -> String {
    switch answer {
    case .deny: return "Don't allow"
    case .once: return AgentPermissionModalView.allowTitle(.once, everySite: false)
    case .session: return AgentPermissionModalView.allowTitle(.session, everySite: everySite)
    case .always: return AgentPermissionModalView.allowTitle(.always, everySite: everySite)
    }
  }

  // MARK: Letting agents use Dew

  /// While the switch is off (`AgentSwitchGate.Decision.ask`): asks the person to let `agent` use Dew, or waits on the
  /// question already open, whoever asked it. Allow turns the switch on (`turnOn`) before the waiting commands go ahead.
  func askToTurnOn(for agent: AgentIdentity, notice: (String) -> Void) async -> Outcome {
    let question = switchQuestion ?? {
      let question = AgentSwitchQuestion(agent: agent)
      switchQuestion = question
      show(question, title: AgentSwitchQuestion.title(agent))
      return question
    }()
    notice("waiting for the person to let AI agents use Dew: Dew is asking them (up to \(Int(Self.waitLimit)) s)")
    return await wait(on: question)
  }

  /// Allow or Not now. Not now starts the gate's quiet period.
  func answer(_ question: AgentSwitchQuestion, allow: Bool) {
    guard switchQuestion === question else { return }
    guard allow else {
      changeGate { $0.declined() }
      return settle(question, .denied)
    }
    turnOn()
    switchTurnedOn()
  }

  /// Closed without an answer (a click beside it, signing out): as Not now.
  func dismissed(_ question: AgentSwitchQuestion) {
    guard switchQuestion === question else { return }
    changeGate { $0.declined() }
    settle(question, .closed)
  }

  func pauseInSettings() {
    changeGate { $0.paused = true }
    if let switchQuestion { settle(switchQuestion, .closed) }
  }

  /// The switch went on, from the question or from Settings: the question is settled as allowed, and a later Off asks
  /// again at once.
  func switchTurnedOn() {
    changeGate { $0.turnedOn() }
    if let switchQuestion { settle(switchQuestion, .allowed) }
  }

  // MARK: Giving a page files

  /// Asks the person whether `agent` may give a page these files, for one command, and waits (`waitLimit`). Each command
  /// asks on its own; a Dew that doesn't ask (`asks` off: dev copies, test runs) lets them go, as it does page access.
  func askToGiveFiles(_ files: [String], to site: String?, for agent: AgentIdentity, thread: UUID? = nil) async -> Outcome {
    guard asks else { return .allowed }
    if let thread, !threadIsKept(thread) { return .closed }
    let question = AgentFileQuestion(agent: agent, site: site, files: files, threadID: thread)
    fileQuestions.append(question)
    show(question, title: question.title)
    return await wait(on: question)
  }

  func answer(_ question: AgentFileQuestion, allow: Bool) {
    guard fileQuestions.contains(where: { $0 === question }) else { return }
    question.ending = AgentAsk.Ending(words: allow ? AgentFileQuestion.sendTitle(question.files.count) : "Don't allow", byPerson: true)
    settle(question, allow ? .allowed : .denied)
  }

  /// Closed without an answer (a click beside it, signing out): nothing is given.
  func dismissed(_ question: AgentFileQuestion) {
    guard fileQuestions.contains(where: { $0 === question }) else { return }
    question.ending = AgentAsk.Ending(words: "Closed", byPerson: false)
    settle(question, .closed)
  }

  // MARK: Questions and their waiters

  private func open(_ agent: AgentIdentity, _ site: String, _ kind: AgentGrant.Kind, _ title: String?, _ thread: UUID?) -> AgentQuestion {
    let question = AgentQuestion(agent: agent, site: site, kind: kind, title: title, threadID: thread)
    if Self.isDewAgent(agent) { question.callID = AppExtras.commandLine?.currentDewAgentCall }
    questions.append(question)
    show(question, title: "\(agent.name) wants to \(question.wants)")
    return question
  }

  /// Shows a question, with a Dock bounce and a notification when Dew is in the background. One in a thread's chat
  /// gets its notification from `present`: also while Dew is in front with the chat out of sight.
  private func show(_ ask: AgentAsk, title: String) {
    present(ask)
    if drawsAttention && !NSApp.isActive {
      NSApp.requestUserAttention(.informationalRequest)
      if ask.threadID == nil { AgentPermissionNotification.post(for: ask, title: title) }
    }
  }

  /// Whether an ask with this id is still open.
  func isOpen(id: UUID) -> Bool {
    questions.contains { $0.id == id } || switchQuestion?.id == id || fileQuestions.contains { $0.id == id }
  }

  func isOpen(_ ask: AgentAsk) -> Bool {
    questions.contains { $0 === ask } || switchQuestion === ask || fileQuestions.contains { $0 === ask }
  }

  /// Closes a question and gives its waiting commands the outcome.
  private func settle(_ ask: AgentAsk, _ outcome: Outcome) {
    let waiters = ask.waiters
    ask.waiters = [:]
    ask.waiterRuns = []
    close(ask)
    for waiter in waiters.values { waiter.resume(returning: outcome) }
  }

  private func close(_ ask: AgentAsk) {
    // Gone with no answer and nothing that closed it: its while ran out (`scheduleWithdrawal`).
    if ask.ending == nil { ask.ending = AgentAsk.Ending(words: "No answer", byPerson: false) }
    ask.withdrawal?.cancel()
    if let question = ask as? AgentQuestion, AgentSite.isPasswordManager(question.site) { managerQuestionWent = Date() }
    questions.removeAll { $0 === ask }
    fileQuestions.removeAll { $0 === ask }
    if switchQuestion === ask { switchQuestion = nil }
    withdraw(ask)
    AgentPermissionNotification.remove(for: ask)
  }

  /// Waits for the answer, up to `waitLimit`, or until the tool leaves (the command's task is canceled). Dew Agent waits as
  /// long as its run does: no limit (it runs in Dew; nothing outside stops it).
  private func wait(on question: AgentAsk, run: String? = nil) async -> Outcome {
    let id = UUID()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
        guard !Task.isCancelled else {
          // The tool left before it could wait (while a blank page was asked for its origin): the question stays its
          // while, as it does for one that stopped waiting, rather than for good.
          continuation.resume(returning: .unanswered)
          return scheduleWithdrawal(of: question)
        }
        question.waiters[id] = continuation
        question.waiterRuns.append((id, run))
        question.withdrawal?.cancel()
        question.withdrawal = nil
        guard !Self.isDewAgent(question.agent) else { return }
        Task { @MainActor [weak self, weak question] in
          try? await Task.sleep(for: .seconds(Self.waitLimit))
          if let question { self?.stopWaiting(id, on: question) }
        }
      }
    } onCancel: {
      Task { @MainActor [weak self, weak question] in
        if let question { self?.stopWaiting(id, on: question) }
      }
    }
  }

  private func stopWaiting(_ id: UUID, on question: AgentAsk) {
    guard let waiter = question.waiters.removeValue(forKey: id) else { return }
    question.waiterRuns.removeAll { $0.id == id }
    waiter.resume(returning: .unanswered)
    scheduleWithdrawal(of: question)
  }

  /// A question nobody waits for any more stays open `openWithoutWaiters`, then goes. A file question goes at once: its
  /// one command has failed, so an answer would give nothing.
  private func scheduleWithdrawal(of question: AgentAsk) {
    guard !question.isWaitedFor, isOpen(question), question.withdrawal == nil else { return }
    // Dew Agent's run stopped (Stop, its chat ended): its question goes with it, at once.
    if question is AgentFileQuestion || Self.isDewAgent(question.agent) { return close(question) }
    question.withdrawal = Task { @MainActor [weak self, weak question] in
      try? await Task.sleep(for: .seconds(Self.openWithoutWaiters))
      guard !Task.isCancelled, let question, !question.isWaitedFor else { return }
      self?.close(question)
    }
  }
}

/// The question as a macOS notification, for a Dew in the background: clicking it brings Dew forward, where the
/// question is. Posted only where Dew may already notify (the real app, after the person allowed it for pages); Dew
/// never asks macOS for this itself. It carries no Chromium notification id, so the center's delegate
/// (`AgentNotifications`, shared with Chromium's for sites' notifications on an engine with patch 0038) keeps its click.
enum AgentPermissionNotification {
  static func identifier(_ question: AgentAsk) -> String { "dew.agent-permission.\(question.id.uuidString)" }

  /// `thread`: the ask is in that chat in Agents, and the click opens it there
  /// (`AgentNotifications.outsideThreadKey`), as an outside agent's other asks do.
  @MainActor static func post(for question: AgentAsk, title: String, thread: UUID? = nil) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let id = identifier(question)
    let askID = question.id
    if thread != nil { AgentNotifications.shared.install() }
    let threadText = thread?.uuidString
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
      Task { @MainActor in
        // Answered while the settings were read: nothing goes up for it.
        guard (NSApp.delegate as? AppDelegate)?.agentPermissions?.isOpen(id: askID) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = "Open Dew to allow or deny it. It's waiting for you."
        content.userInfo = threadText.map { [AgentNotifications.outsideThreadKey: $0] } ?? ["dewAgentPermission": true]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { _ in
          // Answered while it went up: it comes down.
          Task { @MainActor in
            guard (NSApp.delegate as? AppDelegate)?.agentPermissions?.isOpen(id: askID) != true else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
          }
        }
      }
    }
  }

  @MainActor static func remove(for question: AgentAsk) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let id = identifier(question)
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
  }
}
