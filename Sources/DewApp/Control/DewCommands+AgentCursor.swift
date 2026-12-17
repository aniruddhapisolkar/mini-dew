import AppKit
import DewCore

/// The agent's pointer on the page it acts on, and the person taking a page over. Input commands (click, type, key,
/// select, scroll) wait while the person
/// has the page (`waitForPerson`), watch it for their use while they run (`acting`), and say where they're about to act
/// (`showTarget`), all drawn by Dew over the page (`AgentCursorOverlay`), never put in it.
extension DewCommands {
  /// Off only to measure what the pointer costs a click (E2E).
  static var drawsAgentCursor = true

  /// How long a command waits for the person to hand a page back: as long as `dew ask-human` waits for an answer. Its
  /// own, not `--timeout` (that's `--wait`'s and `--settled`'s budget for the page, once the command runs); the wait ends
  /// sooner with Resume agent, the pointer leaving, Stop, or the page closing, and its notices keep the tool waiting.
  /// E2E shortens it.
  static var pausedWaitLimit: TimeInterval = 600
  /// A `dew cdp` client's command waits less: under Puppeteer's and Playwright's protocol timeouts (180 s), so it's
  /// answered (try again) rather than sent after the client gave up on it.
  static var cdpPausedWaitLimit: TimeInterval = 120
  static let pausedNotice = "paused: the person is using this page"

  /// Waits while the person has the page: a notice right away and now and then (`dew mcp` passes them on as progress, so
  /// the agent sees why), until it's the agent's again, the limit (exit 6, nothing sent), Stop (exit 10), the agent's
  /// session ending or the page closing. The time waited, or nil when the page was the agent's already. Every command
  /// that changes a page waits here first (`holdsForPerson`).
  func agentWaitForPerson(_ page: TabSummary) async throws -> TimeInterval? {
    guard presence.isPaused(page.id) else { return nil }
    let caller = DewCaller.current
    let notice = Self.notice
    let keepAlive = Task { @MainActor in
      while !Task.isCancelled {
        notice?(Self.pausedNotice)
        try? await Task.sleep(for: .seconds(Self.askHumanNoticeInterval))
      }
    }
    defer { keepAlive.cancel() }
    // `dew press` holds Dew back from coming forward for its run (`commandsThatKeepFocusAway`): not while it waits on the
    // person, who may well bring Dew forward.
    let heldFocus = caller.map { Self.commandsThatKeepFocusAway.contains($0.command) } ?? false
    if heldFocus { AppActivation.dewCommandsRunning -= 1 }
    defer { if heldFocus { AppActivation.dewCommandsRunning += 1 } }
    let started = Date()
    // The person's clicks while they have the page are theirs, on Dew's own controls too (`AgentInput.outside`).
    let end = await AgentInput.outside {
      await presence.waitWhilePaused(page.id, key: caller?.key ?? .anonymous, label: caller?.label ?? "dew",
                                     color: caller?.color, limit: Self.pausedWaitLimit)
    }
    try Task.checkCancellation()
    switch end {
    case .handedBack:
      // The person may have moved it to another thread meanwhile.
      try refuseOtherThreadsPage(page.id)
      return Date().timeIntervalSince(started)
    case .timedOut:
      throw Failure("\(Self.pausedNotice) and didn't hand it back within \(Int(Self.pausedWaitLimit)) s, so nothing was sent. "
                    + "Try again later", code: 6)
    case .stopped:
      throw caller.map(Self.stoppedFailure) ?? Failure("stopped by the person", code: AgentExit.stopped)
    case .sessionEnded:
      throw Failure("session \"\(caller?.sessionName ?? "")\" ended while the person had this page, so nothing was sent")
    case .pageClosed:
      throw Failure("the page was closed while the person had it, so nothing was sent")
    }
  }

  /// Dew's own commands (`dew press`, `dew run`) act on the page in front: they wait for it while the person has it.
  func agentWaitForPersonOnPageInFront() async throws -> TimeInterval? {
    let app = try app
    guard let id = app.activeTabID ?? app.primaryTabID, let summary = app.tab(id) else { return nil }
    return try await waitForPerson(summary)
  }

  /// `dew ui scroll` at a window point: it waits for a page there the person has. (`dew ui` clicks, typing and keys are
  /// refused while any page is the person's: they could press Resume agent.)
  func agentWaitForPerson(at point: NSPoint, in window: NSWindow) async throws -> TimeInterval? {
    guard let page = presence.takeoverWatch.page(at: point, in: window), let summary = try app.tab(page) else { return nil }
    return try await waitForPerson(summary)
  }

  /// What a command that waited for the person says too: the page may have changed under them.
  static func agentNoting(waited: TimeInterval?, _ output: Output) -> Output {
    guard let waited else { return output }
    var output = output
    output.text += "\nwaited \(Int(waited.rounded())) s while the person used this page: look again (dew snapshot) before the next step"
    if var data = output.data as? [String: Any] {
      data["waitedForPerson"] = (waited * 10).rounded() / 10
      output.data = data
    }
    return output
  }

  /// Runs an input command's work with the page watched for the person's use (`AgentTakeoverWatch`): only a page they
  /// can see, in a window.
  func agentActing<T>(on page: TabSummary, _ browser: any BrowserHandle, _ body: () async throws -> T) async rethrows -> T {
    guard let caller = DewCaller.current, browser.view.window != nil else { return try await body() }
    presence.agentActing(on: page.id, view: browser.view, key: caller.key, label: caller.label, color: caller.color)
    defer { presence.agentDone(on: page.id) }
    return try await body()
  }

  /// Shows the agent's pointer at `point` (the page's CSS pixels, as the input goes) and a box round the element there,
  /// just before the input is sent. `find`: a JavaScript expression for the element instead (a list picked by selector);
  /// `focus`: the focused element (keys, typing). Only for a page in a window; never fails the command.
  func agentShowTarget(_ kind: AgentCursorKind, at point: (x: Double, y: Double, label: String)? = nil, find: String? = nil,
                  focus: Bool = false, in browser: any BrowserHandle, page: TabSummary) async {
    // Not in a pop-up or Peek: the pointer is drawn over its page's card, which isn't the pop-up's.
    guard Self.drawsAgentCursor, page.popup == nil, let caller = DewCaller.current, browser.view.window != nil else { return }
    let size = browser.view.bounds.size
    guard size.width > 1, size.height > 1,
          let json = try? await evaluateInDewWorld(browser, Self.cursorTargetScript(point: point.map { ($0.x, $0.y) }, find: find, focus: focus))
            as? [String: Any],
          var facts = AgentCursorGeometry.PageFacts(json: json) else { return }
    facts.pageFrame = browser.dockedPageRect
    let tip = facts.point.map { AgentCursorGeometry.viewPoint($0, facts: facts, viewWidth: size.width) }
    presence.point(on: page.id, AgentPresence.Cursor(kind: kind, point: tip, target: AgentCursorGeometry.highlight(facts, viewSize: size),
                                                     viewSize: size, color: caller.color, label: caller.label, serial: 0))
  }

  /// What the page says about the element an input is about to reach (`AgentCursorGeometry.PageFacts`), asked in Dew's
  /// own world, where the page's scripts can't change what it reads (`getBoundingClientRect` and the rest): its box in the
  /// top document's CSS pixels (into open shadow roots and the frames Dew can see into, their offsets added; none inside
  /// a frame it can't), the click's point, and the viewport's size and pinch zoom. The box is the nearest thing a person
  /// would see as the control (a button round its label's text), not the bit of text hit.
  static func cursorTargetScript(point: (x: Double, y: Double)?, find: String?, focus: Bool) -> String {
    let x = point.map { "\($0.x)" } ?? "null", y = point.map { "\($0.y)" } ?? "null"
    return """
      ((x, y, find, focus) => {
        const origin = fe => {
          const r = fe.getBoundingClientRect(), cs = getComputedStyle(fe);
          return { x: r.left + fe.clientLeft + parseFloat(cs.paddingLeft), y: r.top + fe.clientTop + parseFloat(cs.paddingTop) };
        };
        const inner = fe => { try { return fe.contentDocument; } catch (e) { return null; } };
        const isFrame = el => el.tagName === 'IFRAME' || el.tagName === 'FRAME';
        let el = null, ox = 0, oy = 0, unseen = false;
        if (focus) {
          el = document.activeElement;
          for (let i = 0; el && i < 20; i++) {
            if (el.shadowRoot && el.shadowRoot.activeElement) { el = el.shadowRoot.activeElement; continue; }
            const doc = isFrame(el) ? inner(el) : null;
            if (!doc || !doc.activeElement) break;
            const o = origin(el); ox += o.x; oy += o.y;
            el = doc.activeElement;
          }
          if (el && (el === el.ownerDocument.body || el === el.ownerDocument.documentElement)) el = null;
        } else if (find) {
          el = find();
        } else if (x !== null) {
          el = document.elementFromPoint(x, y);
          for (let i = 0; el && i < 30; i++) {
            if (el.shadowRoot) {
              const deeper = el.shadowRoot.elementFromPoint(x - ox, y - oy);
              if (deeper && deeper !== el) { el = deeper; continue; }
            }
            if (isFrame(el)) {
              const doc = inner(el);
              if (!doc) { unseen = true; break; }
              const o = origin(el); ox += o.x; oy += o.y;
              const deeper = doc.elementFromPoint(x - ox, y - oy);
              if (deeper) { el = deeper; continue; }
            }
            break;
          }
        }
        const vv = self.visualViewport;
        const out = { iw: innerWidth, vs: vv ? vv.scale : 1, vx: vv ? vv.offsetLeft : 0, vy: vv ? vv.offsetTop : 0 };
        if (el && !unseen) {
          const control = el.closest && el.closest('a, button, input, select, textarea, label, summary, [contenteditable=""], [contenteditable=true], '
            + '[role=button], [role=link], [role=checkbox], [role=radio], [role=tab], [role=menuitem], [role=option], [role=switch], '
            + '[role=combobox], [role=textbox], [role=searchbox], [role=slider], [onclick]');
          const r = (control || el).getBoundingClientRect();
          out.rect = [r.left + ox, r.top + oy, r.width, r.height];
          if (x === null && !focus) out.point = [r.left + ox + r.width / 2, r.top + oy + r.height / 2];
        }
        if (x !== null) out.point = [x, y];
        return out;
      })(\(x), \(y), \(find.map { "() => \($0)" } ?? "null"), \(focus))
      """
  }
}
