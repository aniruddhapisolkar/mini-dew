import AppKit
import DewCore

/// A page's permission questions while `dew` drives it: the command that made
/// the page ask says so, `dew dialog` and `dew status` list them, and `dew dialog` turns one down or puts it to the person
/// (`ask`). Only the person allows one (`DewPermissionPrompts`).
extension DewCommands {
  nonisolated static let dialogUsage = "dew dialog [accept [<text>] | dismiss | button <title> | ask] [--tab <page>] [--timeout s]"

  /// Commands that act on a page: their answer says what it's asking (`notingPrompts`). Others whose answer is the page's
  /// content (`js`, `text`, a snapshot…), which a script may read as it is, say it in a notice instead (stderr, or an MCP
  /// progress line). `dialog`, `status` and `ui` list the questions themselves.
  static let commandsThatNotePrompts: Set<String> = ["open", "go", "navigate", "back", "forward", "reload", "wait", "click", "select",
                                                     "type", "key", "scroll", "tools"]
  static let commandsThatListQuestions: Set<String> = ["dialog", "status", "ui", "modal", "ask-human", "batch"]

  /// A question open over a page, where it shows and the page that asked.
  struct OpenQuestion {
    let modal: ModalPresenter.Modal
    let presenter: ModalPresenter
    let tabID: UUID?
  }

  /// Every question open, in every window: the front window's first, the top one of each first (its centered cards, then
  /// its corner cards, newest first).
  func openQuestions(_ app: AppState) -> [OpenQuestion] {
    questionPresenters(app).flatMap { presenter in
      (presenter.stack.reversed() + presenter.corner.reversed()).map {
        OpenQuestion(modal: $0, presenter: presenter, tabID: presenter.asker(of: $0))
      }
    }
  }

  func questionData(_ question: OpenQuestion) -> [String: Any] {
    var data: [String: Any] = ["question": Self.questionName(question.modal), "page": orNull(question.tabID?.uuidString)]
    // In a needs-you card, not over its page (`NeedsYou.held`): only listed and turned down from here.
    if let app = try? app, question.presenter === app.services.needsYou.held { data["held"] = true }
    switch question.modal {
    case .permission(let r, _):
      data["kind"] = "permission"
      data["site"] = orNull(r.origin?.host)
      data["wants"] = DewPermissionPrompts.wants(r.kinds)
      data["permissions"] = r.kinds.map(\.rawValue).sorted()
    case .mediaCapture(let r, _, _):
      data["kind"] = "permission"
      // An extension's own page by the extension's name, as its card says, not its id.
      if let name = (try? app).flatMap({ ExtensionsSystem.name(asking: r.origin, in: $0.extensions) }) {
        data["site"] = name
      } else {
        data["site"] = orNull((r.site ?? r.origin)?.host)
      }
      data["wants"] = DewPermissionPrompts.wants(r.kinds)
      data["permissions"] = r.kinds.map(\.rawValue).sorted()
    case .deviceChooser(let r):
      data["kind"] = "permission"
      data["site"] = NSNull()
      data["wants"] = question.modal.promptWants
      data["permissions"] = ["device"]
      data["devices"] = r.state.options.map(\.name)
    case .fileAccess(let r):
      data["kind"] = "permission"
      data["site"] = orNull(r.origin?.host)
      data["wants"] = question.modal.promptWants
      data["permissions"] = ["files"]
    case .passkey(let r):
      let s = r.state
      data["kind"] = "permission"
      data["site"] = s.rpID.isEmpty ? NSNull() : s.rpID
      data["wants"] = question.modal.promptWants
      data["permissions"] = ["passkey"]
      data["step"] = s.step.rawValue
    case .fillAsk(let r):
      data["kind"] = r.copies ? "copy" : "fill"
      data["title"] = r.title
    case .jsDialog: data["kind"] = "dialog"
    case .confirmation: data["kind"] = "confirmation"
    default: data["kind"] = question.modal.isAgentQuestion ? "agent" : "other"
    }
    return data
  }

  /// A command on a page with a permission question open when it returns says so: its text gets a line about each, and
  /// its data `permissions` (`commandsThatNotePrompts`; the others send a notice). Nothing waits for one: a question
  /// that comes after (a hop after the input) is said by the next command on the page, and `--settled` or `--wait` see
  /// one that comes while they wait.
  func notingPrompts(_ output: Output, command: String) -> Output {
    guard !Self.commandsThatListQuestions.contains(command), let caller = DewCaller.current, !caller.touched.isEmpty,
          let app = try? app else { return output }
    let asking = openQuestions(app).filter { q in q.modal.isPermissionPrompt && q.tabID.map(caller.touched.contains) == true }
    guard !asking.isEmpty else { return output }
    let notes = asking.map { DewPermissionPrompts.note(wants: $0.modal.promptWants ?? "", tab: $0.tabID.map(Self.shortID)) }
    guard Self.commandsThatNotePrompts.contains(command) else {
      notes.forEach { Self.notice?($0) }
      return output
    }
    var noted = output
    noted.text += notes.map { "\n" + $0 }.joined()
    if var data = noted.data as? [String: Any] {
      data["permissions"] = asking.map(questionData)
      noted.data = data
    }
    return noted
  }

  /// `dew ui` input drives Dew's own UI, where a click or a key (Return) could press a permission question's Allow:
  /// refused while one is on top in `window` (the window input goes to) or in a mini-window. Page input (and `dew press`,
  /// which runs a Dew command or sends the key to the page) goes to the page's renderer, which can't reach the question.
  func requireNoPermissionQuestion(in window: NSWindow? = nil) throws {
    guard let app = try? app else { return }
    let target = window.flatMap(windowState(of:)) ?? app.activeApp
    // The lists drawn now (the window's own, its shown pages', the mini-windows'): a question on a hidden page waits
    // with its page and can't be pressed.
    let presenters = target.cards.presentersWithMiniWindows
    guard let presenter = presenters.first(where: { $0.current?.isPermissionPrompt == true }), let top = presenter.current else { return }
    throw Failure(DewPermissionPrompts.questionOpenMessage(wants: top.promptWants ?? "", tab: presenter.asker(of: top).map(Self.shortID)),
                  code: DewPermissionPrompts.personOnlyCode)
  }

  /// The questions a `dew dialog` without `--tab` looks at. In an agent session, only its own (its window's, its
  /// pages'): it never answers a question of the person's (their own page's permission, a confirm) by being first.
  func questionsInReach(_ app: AppState, _ open: [OpenQuestion]) -> [OpenQuestion] {
    guard let workspace = sessionWorkspace else { return open }
    let windows = Set(app.allWindows.filter { $0.currentWorkspace === workspace }.map { ObjectIdentifier($0.cards.windowPresenter) })
    return open.filter { question in
      windows.contains(ObjectIdentifier(question.presenter))
        || question.tabID.flatMap { app.library.tab(withID: $0)?.workspace } === workspace
    }
  }
}
