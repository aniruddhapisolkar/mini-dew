import AppKit
import DewCore

/// Questions to the person from `dew`: the needs-you cards `dew ui` input may not land on, and `dew dialog ask`
/// (`CommandLineExtras`).
extension DewCommands {
  /// `dew ui` input landing on a card at `window`'s top right (its frame, or a control of it holding the keyboard) is
  /// refused: a needs-you card or a page's question moved there (a site's permission, an agent's box); only the person
  /// answers them. Input elsewhere in the window goes on. The card frames are in the coordinates of the
  /// view that drew them (a main window's corner layer, a mini-window's root view; top-left), so the point and the
  /// focused control are taken there.
  func agentRequireNoNeedsYouCard(at point: NSPoint?, in window: NSWindow) throws {
    guard let app = try? app else { return }
    let needsYou = app.services.needsYou
    let mini = app.services.miniWindows.tabID(for: window)
    let host: NeedsYou.Host? = mini.map { .miniWindow($0) } ?? windowState(of: window).map(needsYou.host(of:))
    guard let host else { return }
    let presenter = mini.flatMap { app.services.miniWindows.modals(for: $0) } ?? windowState(of: window)?.modals
    // What the corner shows: nothing while a centered card is up there (it yields).
    let pages = presenter?.current == nil ? presenter?.corner ?? [] : []
    let cards = needsYou.cards(for: host)
    guard !pages.isEmpty || !cards.isEmpty else { return }
    let frames = needsYou.cardFrames[host] ?? []
    let drawn: NSView? = mini != nil ? window.contentView : needsYou.cornerLayers.allObjects.first { $0.window === window }
    func local(_ rect: NSRect, from view: NSView?) -> CGRect? {
      guard let drawn else { return nil }
      var r = drawn.convert(rect, from: view)
      if !drawn.isFlipped { r.origin.y = drawn.bounds.height - r.maxY }
      return r
    }
    let landing = point.flatMap { local(NSRect(origin: $0, size: .zero), from: nil) }.map { p in frames.contains { $0.contains(p.origin) } } ?? false
    var focused = false
    if let responder = window.firstResponder as? NSView, let drawn, responder.isDescendant(of: drawn) {
      if responder === drawn {
        // The corner layer itself holds the keyboard for its cards; a mini-window's root is its whole page, so its
        // own focus says nothing about a card. (A card has no field of its own.)
        focused = mini == nil
      }
    }
    guard landing || focused else { return }
    // The card's own words only when one card shows, so the one hit is the one named; else the column's.
    if pages.count + cards.count == 1, let page = pages.first {
      let message = page.isAgentQuestion ? agentQuestionIsOpen().message
        : DewPermissionPrompts.questionOpenMessage(wants: page.promptWants ?? "to open another app", tab: presenter?.asker(of: page).map(Self.shortID))
      throw Failure(message, code: DewPermissionPrompts.personOnlyCode)
    }
    if pages.isEmpty, cards.count == 1, let card = cards.first {
      // A hidden page's question: neutral words, never its page's title (a private window's page is the person's).
      let message = card.kind == .waitingPage
        ? "that's on a card for a site's question waiting on a page not shown: only the person answers it, on its page in Dew"
        : "that's on a card where an agent needs the person (\(card.title)): only they answer it, in Dew"
      throw Failure(message, code: DewPermissionPrompts.personOnlyCode)
    }
    throw Failure(Self.cornerCardsMessage, code: DewPermissionPrompts.personOnlyCode)
  }

  /// `dew ui` input on one of several cards at a window's top right: which one isn't said (each has its own words).
  static let cornerCardsMessage = "that's on a card at the top right of Dew's window, a question only the person answers: "
    + "they answer it in Dew (dew dialog lists a page's)"

  /// `dew dialog ask`: the page's permission question goes to the person, with a banner over the page ("This page wants
  /// your camera"); its own buttons answer it, and the command waits for that answer.
  func agentAskAboutPrompt(_ asked: OpenQuestion, wants: String, _ args: DewArguments) async throws -> Output {
    switch asked.modal {
    case .deviceChooser, .fileAccess:
      throw Failure("dew dialog ask can't put a device chooser or a question about files to the person yet: they answer it in Dew (dew dialog deny turns it down)")
    case .fillAsk:
      throw Failure("a fill or copy is the person's: they answer it in Dew with Touch ID; dew dialog dismiss cancels it")
    case .passkey:
      throw Failure("a passkey is the person's: they go on in Dew (with their phone or security key); dew dialog dismiss cancels it")
    default: break
    }
    guard let tabID = asked.tabID, let watched = asked.modal.watchedPrompt else {
      throw Failure("Dew can't tell which page asks this, so it can't put it to the person: they answer it in Dew")
    }
    let summary = try tab(tabID.uuidString)
    let timeout = try timeout(args, default: 600)
    try await requireAgentAccess(toQuestion: asked.modal, in: asked.presenter)
    // That one, by id, where it is now after the wait: gone, or held for the person in a needs-you card
    // meanwhile, it isn't put to them again.
    let current = try app
    guard let owner = questionOwner(asked.modal.id, current) else {
      throw Failure("it isn't asking any more: \(Self.questionName(asked.modal))")
    }
    guard owner !== current.services.needsYou.held else {
      throw Failure("\(Self.questionName(asked.modal)) went to the person in a needs-you card meanwhile: only they answer it there",
                    code: DewPermissionPrompts.personOnlyCode)
    }
    if let open = presence.question(on: tabID) {
      throw Failure("that page already has a question to the person open (\"\(Self.clip(open.message, 40))\")", code: AgentExit.asking)
    }
    // The person's answer to the page's question answers this banner (not a later one, after this one timed out).
    let questionID = UUID()
    watched.whenAnswered { [presence] outcome in presence.resolve(questionID, .prompt(outcome)) }
    // Its page left the screen and the question went back to a needs-you card (a running job's page): the wait ends
    // at once and nothing is answered.
    let needsYou = (try? app)?.services.needsYou
    needsYou?.whenHeld(asked.modal.id) { [presence] in presence.resolve(questionID, .withdrawn) }
    defer { needsYou?.stopWaiting(asked.modal.id) }
    let caller = DewCaller.current ?? DewCaller(command: "dialog", identity: nil)
    let answer = await putToPerson(summary, message: DewPermissionPrompts.question(wants: wants), allowsReply: false, forPrompt: true,
                                   questionID: questionID, timeout: timeout)
    let page = summary.id.uuidString
    switch answer {
    case .prompt(let outcome):
      let report = DewPermissionPrompts.report(outcome, wants: wants)
      let said: String
      switch outcome {
      case .allowed: said = "allowed"
      case .denied: said = "denied"
      case .closed: said = "closed"
      }
      var output = Output(report.text, data: ["answer": said, "wants": wants, "page": page])
      output.code = report.code
      return output
    case .cant(let text):
      // Turned down with the banner: the page's question goes too, from wherever it is now (a mini-window took it, I);
      // not one held for the person meanwhile.
      if let app = try? app,
         let owner = questionPresenters(app).first(where: { $0.owns(asked.modal.id) }),
         owner !== app.services.needsYou.held {
        owner.remove(id: asked.modal.id)
        ModalPresenter.answerDefault(asked.modal)
      }
      var output = Output(text.flatMap { $0.isEmpty ? nil : "can't: \($0)" } ?? "can't", data: ["answer": "cant", "wants": wants, "page": page])
      output.code = AgentExit.cant
      return output
    default:
      throw unansweredFailure(answer, caller: caller, timeout: timeout, page: summary.overriddenTitle ?? summary.title)
    }
  }
}
