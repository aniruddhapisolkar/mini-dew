import AppKit
import DewCore

/// An agent's question on a page in the needs-you cards (`dew ask-human`; in Dew's own build Dew Agent's notice too): a
/// card while its banner isn't on screen, answered there as the banner answers it. In Dew's own build the chat in Agents
/// that holds its row answers it too (`NeedsYouAgentExtras.answeringThread`).
extension NeedsYou {
  /// Card id of a page question.
  static func pageAskID(_ question: AgentPresence.Question) -> String { "askHuman.\(question.id.uuidString)" }

  /// The questions on pages live now, with where each is answered (`liveAsks`); not `dew dialog ask`'s, whose page
  /// question is its own card.
  func pageAsks(app: AppState, services: AppServices, seen: (String) -> Date) -> [(entry: Entry, reach: Reach)] {
    AgentPresence.shared.questions.values.filter { !$0.forPrompt }.map { question in
      let id = Self.pageAskID(question)
      return (Entry(id: id, kind: .askHuman, created: seen(id), agent: question.label,
                    task: answeringThread(question, in: app).flatMap { services.library.agentThread($0)?.title },
                    need: question.message, tabID: question.tabID, request: question.id, notice: question.isNotice,
                    allowsReply: question.allowsReply),
              Reach(isOnScreen: { [weak self] in self?.pageAskOnScreen(question, in: app) ?? true },
                    goTo: { [weak self] in self?.revealPageAsk(question, in: app) }))
    }
  }

  /// Their ids only (`askIDs`).
  func pageAskIDs() -> [String] {
    AgentPresence.shared.questions.values.filter { !$0.forPrompt }.map(Self.pageAskID)
  }

  /// The chat in Agents that can answer `question`, in Dew's own build.
  func answeringThread(_ question: AgentPresence.Question, in app: AppState) -> UUID? {
    AppExtras.needsYouAgents?.answeringThread(question, app: app)
  }

  /// A page question's answer surface is on screen (a covered window counts): its page's banner in a window's
  /// pane the person can see or in its mini-window on screen, or the question in the chat that can answer it.
  func pageAskOnScreen(_ question: AgentPresence.Question, in app: AppState) -> Bool {
    pageAskOnScreen(question.tabID, thread: answeringThread(question, in: app), in: app)
  }

  /// `pageAskOnScreen` for a question being put (`dew ask-human`, before it's open): `thread` holds its row.
  func pageAskOnScreen(_ tabID: UUID, thread: UUID?, in app: AppState) -> Bool {
    guard let windows = services?.windows, let tab = services?.library.tab(withID: tabID) else { return true }
    if let mini = services?.miniWindows.window(for: tab.id) {
      if Self.isOnScreen(mini) { return true }
    } else if windows.open.contains(where: { window in
      !window.isClosed && (window.displayedPrimaryTab === tab || window.displayedSecondaryTab === tab)
        && Self.isOnScreen(window, in: windows)
    }) {
      return true
    }
    return thread.map { AppExtras.needsYouAgents?.chatIsOnScreen($0, app: app) ?? false } ?? false
  }

  /// A page question's Go to it: the chat in Agents that can answer it (by its id), else its page selected in its
  /// window, or its mini-window brought forward with its banner (`showPage`). A notice opens its chat.
  private func revealPageAsk(_ question: AgentPresence.Question, in app: AppState) {
    if let thread = answeringThread(question, in: app), app.actions.openAgentThreadChat(thread) {
      services?.windows?.showActiveWindow()
      NSApp.activate()
      return
    }
    AgentPresence.shared.showPage?(question.tabID)
    question.opensChat?(nil)
  }

  /// The `dew ask-human` question `entry` is, while it's still open on its page.
  func pageAsk(_ entry: Entry) -> AgentPresence.Question? {
    guard entry.kind == .askHuman, let tabID = entry.tabID, let question = AgentPresence.shared.question(on: tabID),
          question.id == entry.request else { return nil }
    return question
  }

  /// Whether a page question's card answers it in place: one asked without `--reply`, not a notice.
  func pageAskAnswersInCard(_ entry: Entry) -> Bool {
    pageAsk(entry).map { !$0.isNotice && !$0.allowsReply } ?? false
  }

  /// What a page question's card's answers are drawn from (`NeedsYouColumn.signature`).
  func pageAskSignature(_ entry: Entry) -> [String] {
    pageAsk(entry).map { ["page \($0.id) \($0.isNotice) \($0.allowsReply)"] } ?? []
  }

  /// `dew ask-human`'s Done or Skip in a card (one asked without `--reply`), as its page's banner answers
  /// (`AgentQuestionBanner`): one it can't take keeps the card up with why.
  func answerPageAsk(_ entry: Entry, done: Bool, in host: Host) {
    guard mayAnswer(entry, in: host), let question = pageAsk(entry), !question.isNotice, !question.allowsReply else { return }
    if let problem = AgentPresence.shared.answerByPerson(question.id, done ? .done(nil) : .cant(nil)) {
      problems[entry.id] = problem
      return
    }
    problems[entry.id] = nil
    refreshSoon()
  }
}

/// `dew ask-human` asked without `--reply` on a page off screen (`NeedsYouPageAskAnswers`), answered as its banner does:
/// Skip (its "Can't") and Done; one it can't take keeps the card up with why.
@MainActor
final class CornerPageAskAnswers: NSView, CornerPart {
  private let stack: CornerStack

  init(app: AppState, entry: NeedsYou.Entry, host: NeedsYou.Host) {
    let needsYou = app.services.needsYou
    let answer: (Bool) -> Void = { [weak needsYou] done in
      guard let needsYou else { return }
      needsYou.answerPageAsk(entry, done: done, in: host)
      if needsYou.problems[entry.id] == nil { needsYou.keysBack(from: host, now: true) }
    }
    stack = CornerStack([CornerButtonRow(app: app, buttons: [
      PromptCard.Button(title: "Done", role: .mainAction, testID: "needsYou.agent.question.done.\(entry.id)", shortcutEnabled: false) { answer(true) },
      PromptCard.Button(title: "Skip", role: .cancelAction, testID: "needsYou.agent.question.cant.\(entry.id)", shortcutEnabled: false) { answer(false) },
    ])], spacing: 8)
    super.init(frame: .zero)
    addSubview(stack)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  func height(width: CGFloat) -> CGFloat { stack.height(width: width) }

  override func layout() {
    super.layout()
    stack.frame = bounds
  }
}
