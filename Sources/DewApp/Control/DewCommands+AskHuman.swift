import AppKit
import DewCore
import UserNotifications

/// Questions to the person (`dew ask-human`, and `dew dialog ask`'s): a banner over the page, a needs-you card while it's
/// off screen, a notification while Dew isn't in front. In Dew's own build, a page of an outside agent's chat in Agents
/// also puts the question in that chat (`CommandLineExtras.questionThread`).
extension DewCommands {
  /// How often `dew ask-human` says it's still waiting (E2E shortens it).
  static var askHumanNoticeInterval: TimeInterval = 20

  func askHuman(_ args: DewArguments) async throws -> Output {
    try requireBrowser()
    guard let message = args.rest(from: 0)?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else {
      throw Failure("usage: dew ask-human \"MESSAGE\" [--point <target>] [--tab <page>] [--reply] [--timeout s]", code: 2)
    }
    let summary = try tab(args[option: "tab"])
    if presence.question(on: summary.id) != nil {
      throw Failure("that page already has a question to the person open", code: AgentExit.asking)
    }
    let timeout = try timeout(args, default: 600)
    let caller = DewCaller.current ?? DewCaller(command: "ask-human", sessionID: nil, identity: nil)
    let page = summary.overriddenTitle ?? summary.title
    // Where on the page: brought into view and shown, with an arrow from the banner, until the person answers.
    let questionID = UUID()
    if let target = args[option: "point"] {
      try refuseUnderErrorCard(summary)
      try await requireAgentAccess(to: summary)
      let spec = AgentPresence.Pointing(style: .box, text: nil, agent: Self.author(caller), color: caller.color, rect: nil, innerWidth: 1,
                                        fromQuestion: true)
      _ = try await place(target, spec, id: "ask", page: summary, browser: try await browser(summary), key: caller.key, life: nil,
                          question: questionID, scroll: true)
    }
    let answer = await putToPerson(summary, message: message, allowsReply: args.has("reply"), questionID: questionID, timeout: timeout)
    // Not answered (busy, timed out, taken back): it goes with the question all the same.
    presence.changePointings { $0.answered(questionID) }
    let reply: (String?) -> Any = { orNull($0.flatMap { $0.isEmpty ? nil : $0 }) }
    switch answer {
    case .done(let text):
      return Output(text.flatMap { $0.isEmpty ? nil : $0 } ?? "done", data: ["answer": "done", "reply": reply(text), "page": summary.id.uuidString])
    case .cant(let text):
      var output = Output(text.flatMap { $0.isEmpty ? nil : "can't: \($0)" } ?? "can't",
                          data: ["answer": "cant", "reply": reply(text), "page": summary.id.uuidString])
      output.code = AgentExit.cant
      return output
    default:
      throw unansweredFailure(answer, caller: caller, timeout: timeout, page: page)
    }
  }

  /// Why a question to the person came back without their answer.
  func unansweredFailure(_ answer: AgentPresence.Answer, caller: DewCaller, timeout: TimeInterval, page: String) -> Failure {
    switch answer {
    case .timedOut: return Failure("no answer from the person in \(Int(timeout)) s (on \(Self.clip(page, 40)))", code: 6)
    case .withdrawn:
      if presence.isStopped(caller.allKeys) { return Self.stoppedFailure(caller) }
      return Failure("the question was taken back")
    case .pageClosed: return Failure("the page was closed before the person answered")
    default: return Failure("that page already has a question to the person open", code: AgentExit.asking)
    }
  }

  /// Puts a question to the person on a page (`ask-human`'s banner, and its notification when they won't see it) and waits
  /// for their answer. `forPrompt`: for the page's permission question, which answers it (`dew dialog ask`).
  func putToPerson(_ summary: TabSummary, message: String, allowsReply: Bool, forPrompt: Bool = false,
                   questionID: UUID = UUID(), timeout: TimeInterval) async -> AgentPresence.Answer {
    let caller = DewCaller.current ?? DewCaller(command: "ask-human", sessionID: nil, identity: nil)
    // A page of a session's workspace becomes the one it shows, so the question is in its window. Never in Agents: its
    // main page is the person's chat; the question shows in its thread there instead.
    if let app = delegate?.appState, let tab = app.library.tab(withID: summary.id), let ws = tab.workspace, !ws.isAgents,
       ws !== app.currentWorkspace, ws.primaryTab !== tab, !tab.displayInSideView {
      app.actions.setPrimary(tab, in: ws)
      delegate?.services?.windows.window(showing: ws)?.refreshDisplayedTabs()
    }
    // A page that's closed takes its question with it.
    let watch = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, let question = self.presence.question(on: summary.id) else { return }
        let tab = self.delegate?.appState?.library.tab(withID: summary.id)
        if tab == nil || tab?.liveState.pendingDeletion == true { self.presence.resolve(question.id, .pageClosed) }
      }
    }
    // A notice now and then while the person takes their time (`DewNotice`): the tool's wait is per read, so each one
    // keeps it waiting, and `dew mcp` passes them on as progress, so the agent sees it's waiting on the person.
    let notice = Self.notice
    let keepAlive = Task { @MainActor in
      // The first right away (a tool given a short --timeout hears it before its first wait ends), then one a while.
      var wait: TimeInterval = 1
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(wait))
        guard !Task.isCancelled else { return }
        notice?("waiting for the person: \(Self.clip(message, 80))")
        wait = Self.askHumanNoticeInterval
      }
    }
    defer { watch.cancel(); keepAlive.cancel() }
    // The notification goes out without waiting on it (the first one waits on macOS's permission prompt): the question
    // is put at once.
    var notification: String?
    // A page of an outside agent's thread in Agents: the thread needs the person, the question in it.
    // Only a question that will be put: one already open on the page makes this one `.busy`.
    let extras = AppExtras.commandLine
    let thread = forPrompt || presence.question(on: summary.id) != nil ? nil : extras?.questionThread(self, summary.id)
    if let thread { extras?.noteThreadQuestion(self, thread, questionID: questionID, message: message) }
    // On screen by its card's rule (a covered window counts): its banner in a window's pane or its mini-window,
    // or its row in the chat that answers it. Off screen, a needs-you card (`NeedsYou`) while one can show; then no
    // notification. Not for `dew dialog ask`: the page's own question is its card.
    let needsYou = delegate?.appState?.services.needsYou
    let onScreen = delegate?.appState.map { app in needsYou?.pageAskOnScreen(summary.id, thread: thread, in: app) ?? false } ?? false
    let cardShows = !forPrompt && !onScreen && needsYou?.notifies("askHuman.\(questionID.uuidString)") == false
    if !NSApp.isActive || !onScreen, !cardShows, delegate?.options.isDevOrTestLaunch == false {
      let id = "dew.ask-human.\(UUID().uuidString)"
      notification = id
      Task { await Self.notify(id: id, title: "\(caller.label) needs you", body: message, tabID: summary.id, questionID: questionID) }
    }
    let answer = await presence.ask(tabID: summary.id, message: message, key: caller.key, label: caller.label, color: caller.color,
                                    allowsReply: allowsReply, forPrompt: forPrompt, opensChat: forPrompt ? nil : Self.opensChat,
                                    questionID: questionID, timeout: timeout)
    if let thread { extras?.noteThreadAnswer(self, thread, questionID: questionID, answer: answer) }
    if let notification {
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notification])
      UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [notification])
    }
    return answer
  }

  /// A notification for a question while Dew isn't in front or the page isn't on screen (the banner is on the page
  /// either way). The caller keeps it to dev and test launches' never.
  static func notify(id: String, title: String, body: String, tabID: UUID, questionID: UUID) async {
    let center = UNUserNotificationCenter.current()
    AgentNotifications.shared.install()
    guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.userInfo = ["tab": tabID.uuidString]
    // Its question may have ended while macOS asked about notifications: then nothing goes out (and anything that did
    // is taken back). That question, by id: another one on the same page since doesn't keep it (F).
    @MainActor func open() -> Bool { AgentPresence.shared.question(on: tabID)?.id == questionID }
    guard open() else { return }
    try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    if !open() {
      center.removeDeliveredNotifications(withIdentifiers: [id])
      center.removePendingNotificationRequests(withIdentifiers: [id])
    }
  }
}
