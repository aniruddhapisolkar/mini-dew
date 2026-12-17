import Foundation

/// What Dew is about to do to pages that may ask first: a page with unsaved changes asks before it's left ("Leave
/// site?", its beforeunload), and the question says what leaving it means.
public enum LeaveAction: Sendable, Equatable {
  /// Closing them: Done, a workspace closed or archived, a profile deleted.
  case close
  /// Moving them to a workspace on another profile (`toProfile`: its name), where they open again.
  case move(toProfile: String)
  /// Their workspace now opens pages in another profile (`toProfile`: its name): they open again in it.
  case changeProfile(toProfile: String)
  /// Their workspace's Incognito turned on or off (`toProfile`: where they open again, "Incognito" or a profile's name).
  case incognito(on: Bool, toProfile: String)
  /// Their profile (`name`) is deleted: they open again in another one (their workspace's, or the one taking over).
  case deleteProfile(name: String)
}

/// The one question for an action whose pages asked before they're left (`TabRuntime.askBeforeLeaving`): which pages,
/// and the person's answer, Leave for every page or Stay for every page.
@MainActor
public final class LeaveQuestion {
  public let action: LeaveAction
  /// The pages that asked, in the order the action gave them.
  public let pages: [BrowserTab]
  /// Answered, by the person or because the question was withdrawn.
  public private(set) var isAnswered = false
  /// Set by whoever shows it: no page asks any more (each went to another site or closed by itself), so the question
  /// goes, and the action goes ahead.
  public var onWithdrawn: (@MainActor () -> Void)?
  private let reply: @MainActor (Bool) -> Void

  init(action: LeaveAction, pages: [BrowserTab], reply: @escaping @MainActor (Bool) -> Void) {
    self.action = action
    self.pages = pages
    self.reply = reply
  }

  /// The person's answer: true leaves every page (the action goes ahead), false stays (nothing happens).
  public func answer(leave: Bool) {
    guard !isAnswered else { return }
    isAnswered = true
    reply(leave)
  }

  func withdraw() {
    guard !isAnswered else { return }
    isAnswered = true
    onWithdrawn?()
  }
}

/// Pages asked before Dew leaves them, for actions running now (`TabRuntime.askBeforeLeaving`). Each page with a
/// beforeunload handler runs it without closing (`BrowserHandle.askBeforeLeaving`); a page that asks the person sends
/// its "Leave site?" dialog, which is held here rather than shown over the page. Once every page has answered or asked,
/// the action goes ahead (none asked) or the pages that asked make one question; its answer answers each of them.
/// Actions of one kind started in the same turn (a selection's pages moved one by one, the steps of one Undo) join
/// one run: one question for them all.
@MainActor
final class LeavingPages {
  /// Runs `work` once a page has had long enough to answer without asking, 3 s: one that hasn't by then (a hung page)
  /// counts as leaving, as Chromium's own close does once its beforeunload times out (tests run it themselves).
  var afterAnswerWait: (@escaping @MainActor () -> Void) -> Void = { work in
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated(work) }
  }
  /// Shows the question (`TabRuntimeHost.ask(leaving:)`).
  var ask: (@MainActor (LeaveQuestion) -> Void)?
  /// Dew is quitting or opening another account's data (`TabRuntimeHost.isEnding`).
  var isEnding: @MainActor () -> Bool = { false }
  /// Runs `work` once this turn is over (tests run it themselves).
  var endOfTurn: (@escaping @MainActor () -> Void) -> Void = { work in DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
  /// Runs `work` a moment later: a page still finishing its last run is asked again then (tests run it themselves).
  var shortlyAfter: (@escaping @MainActor () -> Void) -> Void = { work in
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { MainActor.assumeIsolated(work) }
  }
  private var runs: [ObjectIdentifier: Run] = [:]
  /// Pages asked whose answer hasn't come back from the engine yet. It comes once their handlers finish, a moment after
  /// the person's answer; until then the engine reports no handler (Chromium counts the page as ready to close) and
  /// can't ask them again, so an action right after Stay waits for it rather than leaving them without a question.
  private var unanswered: Set<ObjectIdentifier> = []
  /// The run started this turn, which the turn's other actions of its kind join.
  private var openRun: Run?

  /// One action's pages.
  @MainActor
  final class Run {
    let action: LeaveAction
    /// Each action's, in the order they joined.
    var go: [@MainActor () -> Void]
    /// Pages still to answer, by their handle; each also has its tab.
    var waiting: [ObjectIdentifier: BrowserTab] = [:]
    var handles: [ObjectIdentifier] = []
    /// Pages that asked: held until the question's answer.
    var asked: [(id: ObjectIdentifier, tab: BrowserTab, dialog: any JSDialogRequest)] = []
    var question: LeaveQuestion?
    /// A page said Stay without asking the person.
    var stays = false
    var starting = true
    var finished = false
    init(action: LeaveAction) {
      self.action = action
      go = []
    }
  }

  /// The page's last ask hasn't been answered by the engine yet: it may still ask (`TabRuntime.askBeforeLeaving`).
  func isSettling(_ handle: any BrowserHandle) -> Bool { unanswered.contains(ObjectIdentifier(handle)) }

  /// One of `pages` is being asked for an earlier action: this one waits for that answer (nothing more is asked). Not
  /// an action of this turn's run, which joins it.
  func isAsking(_ handle: any BrowserHandle, for action: LeaveAction) -> Bool {
    guard let run = runs[ObjectIdentifier(handle)] else { return false }
    return !(run === openRun && run.action == action)
  }

  func start(_ pages: [(tab: BrowserTab, handle: any BrowserHandle)], action: LeaveAction, go: @escaping @MainActor () -> Void) {
    let run: Run
    if let open = openRun, open.action == action, !open.finished {
      run = open
    } else {
      run = Run(action: action)
      openRun = run
      endOfTurn { [weak self, weak run] in
        guard let self, let run else { return }
        if self.openRun === run { self.openRun = nil }
        run.starting = false
        self.armTimer(run)
        self.settle(run)
      }
    }
    run.go.append(go)
    let new = pages.filter { runs[ObjectIdentifier($0.handle)] !== run }
    for page in new {
      let id = ObjectIdentifier(page.handle)
      run.waiting[id] = page.tab
      run.handles.append(id)
      runs[id] = run
    }
    for page in new { ask(page.handle, in: run) }
  }

  /// Runs the page's handlers for `run`. A page whose last run's answer is still on its way back (asked again right
  /// after Stay) can't be asked yet: it's asked again shortly, within the run's wait. One that can't be asked at all
  /// (gone, or no handler any more) lets go.
  private func ask(_ handle: any BrowserHandle, in run: Run) {
    let id = ObjectIdentifier(handle)
    guard !run.finished, run.waiting[id] != nil else { return }
    let reply = Reply()
    let asked = handle.askBeforeLeaving { [weak self, weak run] leave in
      reply.came = true
      self?.unanswered.remove(id)
      guard let self, let run else { return }
      self.answered(id, leave: leave, in: run)
    }
    if asked {
      if !reply.came { unanswered.insert(id) }
      return
    }
    if handle.mayAskBeforeLeaving || unanswered.contains(id) {
      shortlyAfter { [weak self, weak run, weak handle] in
        guard let self, let run else { return }
        guard let handle else { self.answered(id, leave: true, in: run); return }
        self.ask(handle, in: run)
      }
    } else {
      answered(id, leave: true, in: run)
    }
  }

  private func armTimer(_ run: Run) {
    guard !run.finished, !run.waiting.isEmpty else { return }
    afterAnswerWait { [weak self, weak run] in
      guard let self, let run else { return }
      self.timedOut(run)
    }
  }

  /// A page's "Leave site?" dialog: held for its action's question when the page is being asked. False otherwise (a
  /// reload or a navigation's, shown over the page as before).
  func claim(_ dialog: any JSDialogRequest, from handle: any BrowserHandle) -> Bool {
    guard dialog.kind == .beforeUnload, !dialog.isReload, let run = runs[ObjectIdentifier(handle)], !run.finished else { return false }
    let id = ObjectIdentifier(handle)
    guard let tab = run.waiting.removeValue(forKey: id) else {
      // Asked again after its first answer (a page that asks twice): it gets the same answer.
      return false
    }
    run.asked.append((id, tab, dialog))
    dialog.onEngineCancel = { [weak self, weak run, weak dialog] in
      guard let self, let run, let dialog else { return }
      self.dialogEnded(dialog, in: run)
    }
    settle(run)
    return true
  }

  private func answered(_ id: ObjectIdentifier, leave: Bool, in run: Run) {
    // A page that asked is answered with the question's answer; its own answer after that changes nothing.
    guard !run.finished, run.waiting.removeValue(forKey: id) != nil else { return }
    if !leave { run.stays = true }
    settle(run)
  }

  private func timedOut(_ run: Run) {
    guard !run.finished, !run.waiting.isEmpty else { return }
    run.waiting.removeAll()
    settle(run)
  }

  private func dialogEnded(_ dialog: any JSDialogRequest, in run: Run) {
    guard !run.finished else { return }
    run.asked.removeAll { $0.dialog === dialog }
    guard run.asked.isEmpty, let question = run.question else { return }
    question.withdraw()
    // Taken down because Dew is quitting (its pages closing): the action doesn't run then, so quitting leaves the pages
    // where they were, as it did before the question.
    finish(run, leave: !run.stays && !isEnding())
  }

  private func settle(_ run: Run) {
    guard !run.starting, !run.finished, run.waiting.isEmpty, run.question == nil else { return }
    if run.stays || run.asked.isEmpty {
      finish(run, leave: !run.stays)
      return
    }
    // In the action's order, whenever each asked (one still busy asks later).
    let order = Dictionary(run.handles.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    let pages = run.asked.sorted { order[$0.id, default: 0] < order[$1.id, default: 0] }.map(\.tab)
    let question = LeaveQuestion(action: run.action, pages: pages) { [weak self, weak run] leave in
      guard let self, let run else { return }
      self.finish(run, leave: leave)
    }
    run.question = question
    if let ask { ask(question) } else { question.answer(leave: false) }
  }

  private func finish(_ run: Run, leave: Bool) {
    guard !run.finished else { return }
    run.finished = true
    if openRun === run { openRun = nil }
    for id in run.handles where runs[id] === run { runs[id] = nil }
    for page in run.asked {
      page.dialog.onEngineCancel = nil
      page.dialog.respond(accept: leave, text: nil)
    }
    let go = run.go
    run.go = []
    if leave { for action in go { action() } }
  }
}

/// Whether an ask's answer came back before the ask returned (a page that lets go answers at once).
@MainActor
private final class Reply {
  var came = false
}
