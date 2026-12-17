import AppKit
import DewCore
import Observation

/// What Dew shows of the agents driving it through `dew`: which pages an agent is acting on (the marker on the page
/// card, `AgentPageOverlay`), the agents active lately with Stop (`AgentsPanel`, from the menu bar), and the questions an
/// agent has put to the person (`dew ask-human`, a banner on the page). One for the app: every window's cards read it.
/// Dew's own build adds the sessions (`dew session`, AgentPresence+Sessions.swift).
@MainActor
@Observable
final class AgentPresence {
  static let shared = AgentPresence()

  /// How long a page keeps its marker after the last command on it ends: an agent's click, look and next click read as
  /// one stretch of work rather than a flicker.
  static let linger: TimeInterval = 3
  /// How long an agent stays in the panel after its last command.
  static let listedFor: TimeInterval = 10 * 60

  /// A page an agent is acting on.
  struct PageMark: Equatable {
    var key: AgentCallerKey
    var label: String
    var color: AgentColor?
    /// Commands on it now.
    var running: Int
    /// With none running: when the marker goes (the last command's end + `linger`).
    var until: Date?
  }

  /// An agent seen lately, as the panel lists it.
  struct Agent: Identifiable, Equatable {
    var key: AgentCallerKey
    var id: AgentCallerKey { key }
    var label: String
    var color: AgentColor?
    var lastActive: Date
    var running: Int
  }

  enum Answer: Equatable {
    case done(String?)
    case cant(String?)
    case timedOut
    /// Taken back: the agent gave up (its `dew` went away) or the person stopped it.
    case withdrawn
    /// The page was closed before an answer.
    case pageClosed
    /// The page already had a question open: this one wasn't put.
    case busy
    /// `dew dialog ask`: the person answered the page's own permission question.
    case prompt(DewPermissionPrompts.Outcome)
  }

  /// A question an agent put to the person on a page.
  struct Question: Identifiable {
    let id: UUID
    let tabID: UUID
    let message: String
    let key: AgentCallerKey
    let label: String
    let color: AgentColor?
    let allowsReply: Bool
    /// Put for a page's permission question (`dew dialog ask`): that question's own buttons answer it, so the banner has
    /// Can't only.
    var forPrompt = false
    /// Dew Agent's question while its chat is closed (`DewCommands.opensChat`): a notice at the page's top that opens the chat,
    /// where it's answered. It has no buttons and never takes the keyboard. Given the window the notice was clicked in, it
    /// opens the chat there; nil (the notification), in a window showing the chat's workspace.
    var opensChat: (@MainActor (AppState?) -> Void)?
    var isNotice: Bool { opensChat != nil }
    let askedAt = Date()
    fileprivate let continuation: CheckedContinuation<Answer, Never>
  }

  var marks: [UUID: PageMark] = [:]
  /// Pop-ups and Peeks an agent is acting on (`--tab popup-<id>`), by their browser, as `marks` has pages: no tab has
  /// them. Their marker is on the pop-up's card (`AgentPopupMarker`); a pop-up kept as a page takes its mark there
  /// (`browserRegistered`).
  var popupMarks: [BrowserID: PageMark] = [:]
  /// Each marked pop-up's opener: the person taking that page over pauses the agent there too (`waitForPerson` goes by
  /// it), and the pop-up's marker says so.
  @ObservationIgnored var popupOpeners: [BrowserID: UUID] = [:]
  private(set) var agents: [AgentCallerKey: Agent] = [:]
  private(set) var stopped: Set<AgentCallerKey> = []
  private(set) var questions: [UUID: Question] = [:]
  /// While above 0, pages don't draw their markers: a `dew screenshot` of the window shows the page, not the agent's own
  /// glow and label over it (`withMarkersHidden`).
  private(set) var markersHidden = 0
  /// The empty part of each page's title row, left of its title (window points, x): where its marker label goes, on the
  /// card's top edge (`AgentEdgeLabel`). Published by the title pill (`TitlePill`) into `PageMarkerSpace`, only while a
  /// page has a marker to place by it.
  var titleGaps: [UUID: ClosedRange<CGFloat>] { PageMarkerSpace.shared.titleGaps }
  /// Ticks the panel's "lately" filter (`listed`) when nothing else changes.
  private(set) var clock = Date()

  // MARK: The agent's pointer, and the person taking over (AgentPresence+Takeover.swift)

  /// Where an agent last pointed on each page it's acting on (`AgentCursorOverlay`); `pointed` keeps it once the marker
  /// has gone (`dew screenshot --page --cursor`).
  var cursors: [UUID: Cursor] = [:]
  @ObservationIgnored var pointed: [UUID: Cursor] = [:]
  /// Pages the person has taken over, and whose turn each is after: an agent's next command there waits
  /// (`waitWhilePaused`). Only this of `takeover`, copied when it changes, so the views don't redraw at the watch's rate.
  var pauses: [UUID: AgentCallerKey] = [:]
  @ObservationIgnored var takeover = AgentTakeover<AgentCallerKey>()
  /// Where a page itself is in its view while DevTools is docked beside it (`BrowserHandle.pageContentRect`); nil: the
  /// whole view. The app's; pointings are placed by it (`pointings(on:)`).
  @ObservationIgnored var pageFrame: ((UUID) -> CGRect?)?
  /// What each watched page's marker says, by agent, for a marker that comes back for a pause.
  @ObservationIgnored var actors: [UUID: [AgentCallerKey: Actor]] = [:]
  /// The views of the pages being watched, held weakly.
  @ObservationIgnored var pageViews: [UUID: WeakView] = [:]
  @ObservationIgnored var pauseWaiters: [UUID: [UUID: PauseWaiter]] = [:]
  @ObservationIgnored lazy var takeoverWatch = AgentTakeoverWatch(presence: self)
  // MARK: What agents point out (AgentPresence+Pointing.swift)

  var pointingBook = PointingBook()
  /// The questions with a pointing up (`ask-human --point`): the banner's VoiceOver hint.
  var pointedQuestions: Set<UUID> = []
  @ObservationIgnored var pointingClock: Task<Void, Never>?
  /// A page has none up any more: its watch goes (`DewCommands+Point`).
  @ObservationIgnored var pointingsEnded: (@MainActor (UUID) -> Void)?
  /// Where Dew's own things over each page are (its marker, a question's banner): what an agent draws
  /// keeps off them (`AgentPointOverlay`). In the card's space (`AgentPointOverlay.cardSpace`).
  var keepClear: [UUID: [String: CGRect]] = [:]
  /// Which view last reported each of them: one going away clears only its own, not the one that took its place (a
  /// question's banner replaced by the next question's appears before the old one goes).
  @ObservationIgnored var keepClearOwners: [UUID: [String: UUID]] = [:]

  /// Whether a page is still open (not closed, not waiting in undo): set by `DewCommands`.
  @ObservationIgnored var pageIsOpen: (@MainActor (UUID) -> Bool)?

  /// What ends each running command, by caller, so Stop can end them.
  @ObservationIgnored private var stoppers: [AgentCallerKey: [UUID: @MainActor () -> Void]] = [:]
  /// The agent runs (identity process keys) seen using each session: stopping one stops the other, and the panel shows
  /// them as one row. Kept until Dew quits.
  private(set) var links: [UUID: [String: String]] = [:]
  /// Shows a page in front: the banner's notification and the panel's "Show" (the person's own click).
  @ObservationIgnored var showPage: (@MainActor (UUID) -> Void)?
  /// A Dew Agent chat (in Dew's own build) has a card waiting for the person (an approval or a hand-off), drawn in an
  /// open panel, seen or not: another agent's `dew press` or `dew ui` could answer it
  /// (`DewCommands.checkNoOpenQuestion`). Not while that chat's panel is closed: cards don't time out.
  @ObservationIgnored var dewAgentIsAsking: (@MainActor () -> Bool)?
  /// Called after any change the menu bar item cares about.
  @ObservationIgnored var onChange: (@MainActor () -> Void)?
  /// Called when an agent places a new question on a page (for Tips).
  @ObservationIgnored var onQuestionAsked: (@MainActor () -> Void)?
  /// Called when the person answers a live agent question from Lazy Search (for Tips).
  @ObservationIgnored var onQuestionAnsweredFromSearch: (@MainActor () -> Void)?
  @ObservationIgnored private var clockTask: Task<Void, Never>?
  /// What Dew's own build keeps here (agents' sessions).
  @ObservationIgnored let extras = ExtrasBag()

  // MARK: Commands

  /// Agents active within `listedFor`, stopped ones, and ones with a question open: most recent first. An agent run
  /// that used a session is that session's row (its commands counted there).
  var listed: [Agent] {
    let asking = Set(questions.values.map(\.key))
    var rows = agents
    for (session, runs) in links {
      let processes = runs.keys
      guard var row = rows[.session(session)] else { continue }
      for process in processes {
        guard let run = rows.removeValue(forKey: .agent(process)) else { continue }
        row.running += run.running
        row.lastActive = max(row.lastActive, run.lastActive)
      }
      rows[.session(session)] = row
    }
    return rows.values
      .filter { clock.timeIntervalSince($0.lastActive) < Self.listedFor || $0.running > 0 || isStopped([$0.key]) || asking.contains($0.key) }
      .sorted { $0.lastActive > $1.lastActive }
  }

  /// Records that an agent run used a session.
  /// Records that an agent run used a session, with the agent's name (for its row, should it need one of its own).
  func link(session: UUID, process: String?, name: String?) {
    guard let process, links[session]?[process] == nil else { return }
    links[session, default: [:]][process] = name ?? process
  }

  /// The keys stopping one also stops: a session's runs, a run's sessions.
  func related(_ key: AgentCallerKey) -> Set<AgentCallerKey> {
    var keys: Set<AgentCallerKey> = [key]
    switch key {
    case .session(let id): for process in (links[id] ?? [:]).keys { keys.insert(.agent(process)) }
    case .agent(let process): for (id, runs) in links where runs[process] != nil { keys.insert(.session(id)) }
    case .anonymous: break
    }
    return keys
  }

  /// Whether a caller with these keys (its session, its run) is stopped, directly or through a linked key: an agent
  /// stopped in one session doesn't carry on in another.
  func isStopped(_ keys: Set<AgentCallerKey>) -> Bool {
    keys.contains { key in !related(key).isDisjoint(with: stopped) }
  }

  /// A command started: its caller shows in the panel.
  func began(_ key: AgentCallerKey, label: String, color: AgentColor?, id: UUID, stop: @escaping @MainActor () -> Void) {
    var agent = agents[key] ?? Agent(key: key, label: label, color: color, lastActive: Date(), running: 0)
    agent.label = label
    agent.color = color
    agent.lastActive = Date()
    agent.running += 1
    agents[key] = agent
    stoppers[key, default: [:]][id] = stop
    keepClockGoing()
    onChange?()
  }

  /// The command acts on this page: it shows the marker until the command ends (and `linger` after).
  func touched(_ tabID: UUID, by key: AgentCallerKey, label: String, color: AgentColor?) {
    var mark = marks[tabID] ?? PageMark(key: key, label: label, color: color, running: 0)
    mark.key = key
    mark.label = label
    mark.color = color
    mark.running += 1
    marks[tabID] = mark
  }

  /// The command acts in this pop-up or Peek: its marker shows on the pop-up's card until the command ends (and `linger`
  /// after).
  func touched(popup browser: BrowserID, opener: UUID?, by key: AgentCallerKey, label: String, color: AgentColor?) {
    if let opener { popupOpeners[browser] = opener }
    var mark = popupMarks[browser] ?? PageMark(key: key, label: label, color: color, running: 0)
    mark.key = key
    mark.label = label
    mark.color = color
    mark.running += 1
    popupMarks[browser] = mark
  }

  /// A command ended: its pages' markers go `linger` later unless another command takes them up.
  func finished(_ key: AgentCallerKey, id: UUID, pages: [UUID], popups: [BrowserID] = []) {
    for browser in popups { released(popup: browser) }
    stoppers[key]?[id] = nil
    if var agent = agents[key] {
      agent.running = max(0, agent.running - 1)
      agent.lastActive = Date()
      agents[key] = agent
    }
    for tabID in pages { released(tabID) }
    onChange?()
  }

  /// What acted on the page (a command, a `dew cdp` client's burst) is done with it: its marker goes `linger` later
  /// unless something else takes it up.
  func released(_ tabID: UUID) {
    guard var mark = marks[tabID] else { return }
    mark.running = max(0, mark.running - 1)
    marks[tabID] = mark
    guard mark.running == 0 else { return }
    removeMarkLater(tabID)
  }

  /// `released` for a pop-up's marker.
  func released(popup browser: BrowserID) {
    guard var mark = popupMarks[browser] else { return }
    mark.running = max(0, mark.running - 1)
    popupMarks[browser] = mark
    guard mark.running == 0 else { return }
    removePopupMarkLater(browser)
  }

  /// The pop-up's marker goes `linger` from now, unless a command takes it up meanwhile or its page is paused (the
  /// marker says so, with Resume agent: `handedBack` starts this again).
  func removePopupMarkLater(_ browser: BrowserID) {
    popupMarks[browser]?.until = Date().addingTimeInterval(Self.linger)
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(Self.linger))
      guard let self, let mark = self.popupMarks[browser], mark.running == 0, let due = mark.until, due <= Date(),
            self.popupOpeners[browser].flatMap({ self.pauses[$0] }) == nil else { return }
      self.popupMarks[browser] = nil
      self.popupOpeners[browser] = nil
    }
  }

  /// A pop-up or Peek became page `tabID` (Keep as page, Pop out, Send to side: the same browser): its marker goes with
  /// it, as an extension's does (`ExtensionDebuggers.browserRegistered`).
  /// A command still running there keeps counting down the pop-up's mark (`caller.touchedPopups`), which is gone: the
  /// page takes it as lingering, never with that count, so nothing is left running on it.
  func browserRegistered(_ browser: BrowserID, tab tabID: UUID) {
    popupOpeners[browser] = nil
    guard var mark = popupMarks.removeValue(forKey: browser) else { return }
    guard marks[tabID] == nil else { return }
    mark.running = 0
    marks[tabID] = mark
    removeMarkLater(tabID)
  }

  /// The page's marker goes `linger` from now, unless a command takes it up meanwhile or the page is paused (its marker
  /// has Resume agent).
  func removeMarkLater(_ tabID: UUID) {
    marks[tabID]?.until = Date().addingTimeInterval(Self.linger)
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(Self.linger))
      // A later command's end set a later time: its own task takes the marker away.
      guard let self, let mark = self.marks[tabID], mark.running == 0, let due = mark.until, due <= Date(), self.pauses[tabID] == nil else { return }
      self.marks[tabID] = nil
      self.cursors[tabID] = nil
    }
  }

  /// The pages a caller is acting on now.
  func pages(of key: AgentCallerKey) -> [UUID] {
    marks.filter { $0.value.key == key && $0.value.running > 0 }.map(\.key)
  }

  /// Runs `body` with the markers hidden (a frame's time to take them off first, when any shows).
  func withMarkersHidden<T>(_ body: () async throws -> T) async rethrows -> T {
    markersHidden += 1
    defer { markersHidden -= 1 }
    if !marks.isEmpty || !popupMarks.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
    return try await body()
  }

  // MARK: Stop

  /// The person's Stop: the caller's next commands are refused (exit 10) until they resume it, what it's running now is
  /// canceled (with a script it's running in a page, `DewCommands.run(as:)`), and its open questions are taken back;
  /// the same for the keys linked to it (`related`).
  /// Told about each Stop (by owner: Dew Agent's chat, which ends its runs; the agents' runs Dew started,
  /// each stopping with its session).
  var stopObservers: [String: @MainActor (AgentCallerKey) -> Void] = [:]

  func stop(_ key: AgentCallerKey) {
    defer { for observe in stopObservers.values { observe(key) } }
    stopped.insert(key)
    let keys = related(key)
    for k in keys { for stop in (stoppers[k] ?? [:]).values { stop() } }
    for question in questions.values where keys.contains(question.key) { resolve(question.id, .withdrawn) }
    for (tabID, mark) in marks where keys.contains(mark.key) { marks[tabID] = nil; cursors[tabID] = nil }
    for (browser, mark) in popupMarks where keys.contains(mark.key) { popupMarks[browser] = nil; popupOpeners[browser] = nil }
    changePointings { $0.ended(keys) }
    UIPointPlayer.shared.clear(keys)
    stopTakeovers(of: keys, .stopped)
    if agents[key] == nil { agents[key] = Agent(key: key, label: key.description, color: nil, lastActive: Date(), running: 0) }
    onChange?()
  }

  func resume(_ key: AgentCallerKey) {
    stopped.subtract(related(key))
    onChange?()
  }

  /// A session that ended leaves the panel.
  /// A session that ended leaves the panel, with the rows of the runs that used it. A stop on it stays on those runs:
  /// archiving a stopped session's workspace doesn't let its agent go, and each such run keeps a row (made now if it
  /// never had one of its own, under that agent's name) so Resume is still there.
  func forget(_ key: AgentCallerKey, color: AgentColor? = nil) {
    let row = agents.removeValue(forKey: key)
    if case .session(let id) = key {
      let runs = links.removeValue(forKey: id) ?? [:]
      if stopped.contains(key) { stopped.formUnion(runs.keys.map(AgentCallerKey.agent)) }
      for (process, name) in runs {
        let run = AgentCallerKey.agent(process)
        if !stopped.contains(run) {
          agents[run] = nil
        } else if agents[run] == nil {
          agents[run] = Agent(key: run, label: name, color: color ?? row?.color, lastActive: row?.lastActive ?? Date(), running: 0)
        }
      }
    }
    stopped.remove(key)
    changePointings { $0.ended([key]) }
    UIPointPlayer.shared.clear([key])
    stopTakeovers(of: [key], .sessionEnded)
    onChange?()
  }

  // MARK: Questions

  /// Puts a question on a page and waits for the person's answer, the timeout, or the caller going away (cancellation).
  func ask(tabID: UUID, message: String, key: AgentCallerKey, label: String, color: AgentColor?, allowsReply: Bool,
           forPrompt: Bool = false, opensChat: (@MainActor (AppState?) -> Void)? = nil, questionID: UUID = UUID(),
           timeout: TimeInterval) async -> Answer {
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
        // Checked and put in one go, before anything awaits: a second question can't slip in between.
        guard questions[tabID] == nil else { return continuation.resume(returning: .busy) }
        let question = Question(id: questionID, tabID: tabID, message: message, key: key, label: label, color: color, allowsReply: allowsReply,
                                forPrompt: forPrompt, opensChat: opensChat, continuation: continuation)
        questions[tabID] = question
        onChange?()
        onQuestionAsked?()
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(timeout))
          self?.resolve(question.id, .timedOut)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.resolve(questionID, .withdrawn) }
    }
  }

  /// What another agent's command hears when it tries to answer a page's question (`answerByPerson`).
  static let onlyYouAnswer = NeedsYou.onlyYouAnswer

  /// Why the person's typed answer can't be taken as it is, or nil (`DewCommands`: too long for its thread's synced
  /// record).
  @ObservationIgnored var answerProblem: (@MainActor (Question, Answer) -> String?)?

  /// The banner's Done or Skip (a click, ↩, esc): the person's alone. Input another agent delivers (`AgentInput`:
  /// `dew ui click`, `press`) is refused and the question stays up, beyond `dew` refusing those while it's open
  /// (`checkNoOpenQuestion`), as Dew Agent's cards do. Words that can't be taken as they are (`answerProblem`) leave it up
  /// too: what to do instead, for the card to show.
  @discardableResult
  func answerByPerson(_ questionID: UUID, _ answer: Answer) -> String? {
    if AgentInput.refuse(Self.onlyYouAnswer) { return nil }
    if let question = questions.values.first(where: { $0.id == questionID }), let problem = answerProblem?(question, answer) { return problem }
    resolve(questionID, answer)
    return nil
  }

  /// Answers a question once; later answers (a click after the timeout) do nothing.
  func resolve(_ questionID: UUID, _ answer: Answer) {
    guard let (tabID, question) = questions.first(where: { $0.value.id == questionID }) else { return }
    questions[tabID] = nil
    changePointings { $0.answered(questionID) }
    question.continuation.resume(returning: answer)
    onChange?()
  }

  func question(on tabID: UUID) -> Question? { questions[tabID] }

  /// Every question open now, oldest first.
  var openQuestions: [Question] { questions.values.sorted { $0.askedAt < $1.askedAt } }

  // MARK: Clock

  /// Ticks once a minute while anything is listed, so agents leave the panel `listedFor` after their last command.
  private func keepClockGoing() {
    clock = Date()
    guard clockTask == nil else { return }
    clockTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(60))
        guard let self else { return }
        self.clock = Date()
        self.onChange?()
        if self.listed.isEmpty { self.clockTask = nil; return }
      }
    }
  }
}

