import AppKit
import DewCore

/// Page content and input for `dew`: JavaScript in the page, and clicks, typing and keys sent through the page's
/// DevTools protocol (`BrowserHandle.devToolsMethod`), which reach the page whether or not Dew is in front (`wake`).
extension DewCommands {
  /// Runs `script` in the page; the result, decoded from JSON (nil for undefined).
  func evaluate(_ browser: any BrowserHandle, _ script: String) async throws -> Any? {
    // While it runs, Stop may end it (`DewCommands.run(as:)`).
    try refuseUnderErrorCard(browser)
    let caller = DewCaller.current
    caller?.beginEvaluating(browser)
    defer { caller?.endEvaluating() }
    // The page still the one allowed (no await between this and the call).
    try refuseMovedPage(browser)
    guard let json = try await browser.evaluateJavaScript(script) else { return nil }
    return DewPageJSON.parse(json)
  }

  static func jsString(_ text: String) -> String {
    (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed])).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
  }

  // MARK: Reading

  func javaScript(_ args: DewArguments) async throws -> Output {
    guard let script = args.rest(from: 0), !script.isEmpty else { throw Failure("usage: dew js <script>  (or: echo 'script' | dew js -)", code: 2) }
    let page = try tab(args[option: "tab"], popups: true)
    try refuseUnderErrorCard(page)
    try await requireAgentAccess(to: page)
    // A script can change the page as much as a click: it waits for a page the person has, as input does.
    let waited = try await waitForPerson(page)
    // They may have taken it to another site meanwhile.
    if waited != nil { try await requireAgentAccess(to: page) }
    let browser = try await browser(page)
    let before = popupsBefore(page)
    let output = Self.noting(waited: waited, try await answering(page, midway: "a dialog opened while the script was running, so it may have done part of its work") { [self] in
      let result: Any?
      do {
        result = try await evaluate(browser, script)
      } catch {
        throw Failure("\(error)")
      }
      switch result {
      case nil, is NSNull: return Output("undefined", data: NSNull())
      case let text as String: return Output(text, data: text)
      default: return Output(Self.json(result!), data: result!)
      }
    })
    // A script's result is its own data (not an object of Dew's): an opened pop-up is said in the text only.
    let noted = await notingOpenedPopups(Output(output.text, data: [:]), on: page, before: before)
    return noted.text == output.text ? output : Output(noted.text, data: output.data)
  }

  /// What can be clicked or typed into (on screen, or everywhere with `all`), with the refs `dew snapshot` gives them:
  /// the same registry in Dew's world (`refRegistry`), so `@3` is one thing whichever listed it. A few cheap queries, not
  /// the snapshot's walk.
  static func elementsScript(start: Int, all: Bool) -> String {
    #"""
    ((all) => {
      const t0 = performance.now();
      \#(refRegistry(start: start))
      \#(pageHelpers)
      const selector = 'a[href], button, input, textarea, select, summary, [contenteditable=""], [contenteditable="true"], '
        + '[role=button], [role=link], [role=checkbox], [role=radio], [role=tab], [role=menuitem], [role=option], '
        + '[role=switch], [role=combobox], [role=textbox], [role=searchbox], [onclick], [tabindex]:not([tabindex="-1"])';
      const out = [], chosen = new Set(), active = deepActive();
      for (const el of document.querySelectorAll(selector)) {
        if (el.tagName === 'INPUT' && el.type === 'hidden') continue;
        let r = el.getBoundingClientRect();
        const style = getComputedStyle(el);
        if (checkable(el) && unseen(el, style, r)) {
          // A checkbox or radio the page draws itself, or hidden by a box around it: where a click on it lands, the input
          // or a label of it (`standIns`), as the snapshot finds it (a hit test where it's on screen).
          const onScreen = t => { const b = t.getBoundingClientRect(); return b.bottom > 0 && b.right > 0 && b.top < innerHeight && b.left < innerWidth; };
          const stands = standIns(el);
          const shown = stands.find(t => onScreen(t) && plainLabel(t, el) && outsideNoModal(t))
            || stands.find(t => onScreen(t) ? hitPoint(el, t, 0, 0, viewportClip()).x !== undefined : all);
          if (!shown) continue;
          r = shown.getBoundingClientRect();
        } else {
          if (r.width < 2 || r.height < 2) continue;
          if (style.visibility === 'hidden' || style.display === 'none' || parseFloat(style.opacity) === 0) continue;
        }
        const onScreen = r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
        if (!all && !onScreen) continue;
        if (!['INPUT', 'TEXTAREA', 'SELECT', 'BUTTON'].includes(el.tagName)) {
          let nested = false;
          for (let p = el.parentElement; p && !nested; p = p.parentElement) nested = chosen.has(p);
          if (nested) continue;
        }
        chosen.add(el);
        const role = roleOf(el) || 'clickable';
        const item = { ref: refOf(el), role, name: nameOf(el, role), x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2),
                       width: Math.round(r.width), height: Math.round(r.height), onScreen };
        if (el.tagName === 'A' && el.href) item.href = el.href;
        const value = valueOf(el, role);
        if (value !== undefined) item.value = value;
        const options = optionsOf(el, role);
        if (options) { item.options = options.opts.map(o => o.t); if (options.more) item.moreOptions = options.more; }
        const states = statesOf(el, active);
        if (states.length) item.states = states;
        if (states.includes('disabled')) item.disabled = true;
        if (states.includes('checked')) item.checked = true;
        if (states.includes('focused')) item.focused = true;
        out.push(item);
      }
      return { doc: R.doc, next: R.next, url: location.href, title: document.title, scrollY: Math.round(scrollY),
               scrollHeight: document.documentElement.scrollHeight, viewport: [innerWidth, innerHeight], elements: out,
               ms: Math.round((performance.now() - t0) * 10) / 10 };
    })(\#(all))
    """#
  }

  func elements(_ args: DewArguments) async throws -> Output {
    let page = try tab(args[option: "tab"], popups: true)
    if var warning = try readErrorCard(page) {
      if var data = warning.data as? [String: Any] { data["elements"] = [Any](); warning.data = data }
      return warning
    }
    try await requireAgentAccess(to: page)
    let browser = try await browser(page)
    return try await answering(page) { [self] in
      let answer = try await givingRefs { [self] start in try await evaluateInDewWorld(browser, Self.elementsScript(start: start, all: args.has("all"))) }
      return try listElements(answer)
    }
  }

  private func listElements(_ answer: Any?) throws -> Output {
    guard let result = answer as? [String: Any],
          let elements = result["elements"] as? [[String: Any]] else { throw Failure("the page has no document yet") }
    var rows: [[String]] = []
    for e in elements {
      var detail = (e["href"] as? String).map { Self.clip($0, 50) } ?? ""
      if let value = e["value"] as? String { detail = "= \(Self.jsString(value))" }
      var flags: [String] = []
      if e["focused"] as? Bool == true { flags.append("focused") }
      if e["disabled"] as? Bool == true { flags.append("disabled") }
      if e["checked"] as? Bool == true { flags.append("checked") }
      for state in e["states"] as? [String] ?? [] where !["focused", "disabled", "checked"].contains(state) { flags.append(state) }
      if e["onScreen"] as? Bool == false { flags.append("off screen") }
      rows.append(["@\(e["ref"] ?? "")", "\(e["role"] ?? "")", Self.clip("\(e["name"] ?? "")", 50), detail, flags.joined(separator: ",")])
    }
    let header = "\(result["title"] as? String ?? "") — \(result["url"] as? String ?? "")\n"
      + "scrolled \(result["scrollY"] ?? 0) of \(result["scrollHeight"] ?? 0)px; viewport \((result["viewport"] as? [Int])?.map(String.init).joined(separator: "×") ?? "")\n"
    var data = result
    data["untrusted"] = "names and values are the page's own words"
    return Output(header + (rows.isEmpty ? "nothing to click on screen (dew elements --all, dew scroll)" : Self.table(rows)), data: data)
  }

  // MARK: Input

  /// How long a page stays awake after the last input: an agent's click, look and next click shouldn't flip it hidden and
  /// back each time (the page sees `visibilitychange`, and what closes on losing focus would close).
  static let awakeFor: Duration = .seconds(30)

  /// Chromium holds a hidden page's input: the DevTools calls answer after some seconds and the page sees nothing. Hidden
  /// is a page behind another, but also every page of a window that's covered or of a hidden app (without
  /// `--disable-backgrounding-occluded-windows`, which only test runs pass). Focus emulation counts as a capture, and a
  /// page being captured is treated as visible, with or without a window, so it stays on while the page is being
  /// driven (`awakeFor`). `setVisible` doesn't do it (tried, 2026-10-31): a page with no window stays hidden.
  func wake(_ summary: TabSummary, _ browser: any BrowserHandle) async throws {
    if awakePages[Self.awakeKey(summary)] != nil { stayAwake(summary) }
    guard try await evaluate(browser, "document.hidden") as? Bool == true else { return }
    _ = try await browser.devToolsMethod("Emulation.setFocusEmulationEnabled", params: ["enabled": true])
    stayAwake(summary)
    let started = Date()
    while try await evaluate(browser, "document.hidden") as? Bool == true {
      guard Date().timeIntervalSince(started) < 2 else {
        throw Failure("that page won't wake up, so it can't take clicks or keys: \(try showingAdvice(summary))")
      }
      try await Task.sleep(for: .milliseconds(30))
    }
  }

  /// A page's key in `awakePages`: its id, or a pop-up's ref (it has a browser of its own to wake).
  static func awakeKey(_ summary: TabSummary) -> String { summary.popup?.ref ?? summary.id.uuidString }

  /// (Re)starts the time until `wake` is undone. By the page's id: nothing here should keep a closed page's browser.
  private func stayAwake(_ summary: TabSummary) {
    let key = Self.awakeKey(summary)
    awakePages[key]?.cancel()
    awakePages[key] = Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.awakeFor)
      guard !Task.isCancelled, let self else { return }
      awakePages[key] = nil
      guard let browser = liveBrowser(summary) else { return }
      _ = try? await browser.devToolsMethod("Emulation.setFocusEmulationEnabled", params: ["enabled": false])
    }
  }

  /// What shows a hidden page: `dew go` for one behind another page, not for a window that's covered or a hidden app.
  func showingAdvice(_ summary: TabSummary) throws -> String {
    let window = try app.runtime.browser(for: browserTab(summary))?.view.window
    if NSApp.isHidden || window?.occlusionState.contains(.visible) == false {
      return "Dew's window is hidden or covered, so show it (dew go won't help)"
    }
    return "dew go \(Self.shortID(summary.id)) first"
  }

  /// How long a page gets to answer before any input is sent.
  static let pageAnswersWithin: Double = 10

  /// How far an input command got. `started`: something has gone to the page. `output`: all of it has, so what happens
  /// next is the page's doing.
  @MainActor final class InputProgress {
    var started = false
    var output: Output?
    /// `--settled`: starts the watch just before the first event goes, so a target that's refused costs nothing.
    var settling: (@MainActor () async throws -> any PageSettling)?
    var watch: (any PageSettling)?
    /// The page draws its popups itself for this input (`holdPopupsInPage`): a `<select>` clicked opens its list in the
    /// page. False on an engine without Chromium patch 0011, where it opens a native menu.
    var popupsInPage = false
    /// That started with this input: the page may not have heard yet (the setting travels apart from input).
    var popupsTakenNow = false
    /// Native list menus closed while this input was being sent (`guardNativeLists`).
    var nativeListsClosed = 0
    /// A click: presses sent so far (the pointer moving isn't one), for what a dialog that opens says was done.
    var pressing = false
    var presses = 0
    /// When a named target must be actionable by (`actionablePoint`): `--timeout` from the command's start, else
    /// `pageAnswersWithin`. `timeoutGiven`: the command's own `--timeout` sets it.
    var readyBy: Date?
    var timeoutGiven = false
    /// While a look at the page is out (`actionablePoint`): when it should have answered by. Each answer is the page
    /// answering, so a long wait for a target isn't taken for a page that doesn't.
    var answerBy: Date?
    /// What a click holds in the page (`self.__dewClick[key]`), let go of when the command ends.
    var clickKey: String?
    /// `--settled`, after a click that pressed: nothing it could change changed (`unchangedSincePress`).
    var unchanged: (@MainActor () async -> Bool?)?
  }

  /// Runs a command that needs the page's answer, without waiting on a page that can't give one: one with an alert open
  /// runs nothing until it's answered, and what's asked of it runs then. So with one open, `body` never starts. One that
  /// opens later stops the command at once, as does the tool leaving (canceled), and with `input` a page that doesn't
  /// answer in time. `send` sends nothing more after that, and what's said is what happened: what has gone can't be undone,
  /// so a retry would repeat it.
  func answering(_ summary: TabSummary, input: InputProgress? = nil, midway: String = "a dialog opened before the page answered",
                 _ body: @escaping @MainActor () async throws -> Output) async throws -> Output {
    if let question = pageDialog(of: summary) {
      throw Failure("the page is waiting on its dialog, so nothing was done: \(question) (dew dialog accept or dismiss answers it)")
    }
    let race = Race<Output>()
    var work: Task<Void, Never>?, watch: Task<Void, Never>?
    defer {
      work?.cancel()
      watch?.cancel()
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        race.continuation = continuation
        work = Task { @MainActor in
          do { race.finish(.success(try await body())) } catch { race.finish(.failure(error)) }
        }
        watch = Task { @MainActor [self] in
          let started = Date()
          while !Task.isCancelled {
            if let question = pageDialog(of: summary) {
              if var sent = input?.output {
                sent.text += "\nthe page is asking: \(question) (dew dialog answers it)"
                if var data = sent.data as? [String: Any] {
                  data["dialog"] = question
                  sent.data = data
                }
                race.finish(.success(sent))
              } else {
                let what = input.map { $0.pressing && $0.presses == 0 ? "a dialog opened before anything was pressed (the pointer had only moved)"
                                         : $0.started ? "a dialog opened partway through, so part of this reached the page (trying again repeats that) and the rest wasn't sent"
                                                  : "a dialog opened before anything was sent" } ?? midway
                race.finish(.failure(Failure("\(what): \(question) (dew dialog accept or dismiss answers it)")))
              }
              return
            }
            // Dew's error card or a certificate warning came up (a click's link to a site that's down or has a bad
            // certificate): what's under it isn't the page, so nothing more is read from it or sent to it.
            if let warning = errorCard(on: summary), !warning.leaving {
              if let sent = input?.output {
                race.finish(.success(notingErrorCard(summary, sent) ?? sent))
              } else {
                race.finish(.failure(Failure(input?.started == true
                  ? "\(warning.isCertificate ? "a certificate warning" : "Dew's error card") for \(warning.host) came up partway "
                    + "through, so part of this reached the page (trying again repeats that) and the rest wasn't sent: "
                    + (warning.isCertificate ? "answer it with dew dialog" : "dew text says its ways out") : warning.refusal)))
              }
              return
            }
            if let input, !input.started, Date() > (input.answerBy ?? started.addingTimeInterval(Self.pageAnswersWithin)) {
              race.finish(.failure(Failure("the page isn't answering (a script still running?), so nothing was sent")))
              return
            }
            try? await Task.sleep(for: .milliseconds(50))
          }
        }
      }
    } onCancel: {
      Task { @MainActor in race.finish(.failure(CancellationError())) }
    }
  }

  /// The alert, confirm or prompt `summary`'s page is waiting on, wherever it's shown.
  func pageDialog(of summary: TabSummary) -> String? {
    guard let app = try? app else { return nil }
    for presenter in questionPresenters(app) {
      if let dialog = presenter.jsDialog(of: summary.id) { return Self.questionName(dialog) }
    }
    return nil
  }

  /// One DevTools input event, unless the command has given up by now.
  func send(_ browser: any BrowserHandle, _ method: String, _ params: [String: any Sendable], progress: InputProgress) async throws {
    try Task.checkCancellation()
    try refuseUnderErrorCard(browser)
    try await refuseExtensionInput(method, params, in: browser)
    try await startSettleWatch(progress)
    progress.started = true
    // The page still the one allowed, right before the input (`startSettleWatch` and the checks above can wait).
    try refuseMovedPage(browser)
    _ = try await browser.devToolsMethod(method, params: params)
  }

  /// An agent's press, key or text never reaches an extension's frame in the page (`ExtensionFrames`): checked before
  /// each press and each key down (a key can move the focus into a password manager's menu, and the next would pick from
  /// it). Escape goes through, so an agent can close such a menu.
  func refuseExtensionInput(_ method: String, _ params: [String: any Sendable], in browser: any BrowserHandle) async throws {
    switch (method, params["type"] as? String) {
    case ("Input.dispatchMouseEvent", "mousePressed"):
      guard let x = params["x"] as? Double, let y = params["y"] as? Double else { return }
      try await refuseExtensionFrame(atX: x, y: y, in: browser)
    case ("Input.dispatchKeyEvent", "keyDown"), ("Input.dispatchKeyEvent", "rawKeyDown"), ("Input.dispatchKeyEvent", "char"), ("Input.insertText", _):
      guard ScopedCDPPolicy.checksInput(method, params: params as [String: Any]) != nil else { return }
      try await refuseExtensionFocus(in: browser)
    default:
      return
    }
  }

  /// `--settled`'s watch, begun before the input's first event.
  func startSettleWatch(_ progress: InputProgress) async throws {
    guard let settling = progress.settling else { return }
    progress.settling = nil
    let watch = try await settling()
    progress.watch = watch
    // Given up on meanwhile: the command's own cleanup may already have run.
    if Task.isCancelled { watch.cancel(); throw CancellationError() }
  }

  // MARK: Pointing

  /// The viewport point (CSS pixels) of `target`: `@3`, `x,y`, `text=Sign in`, or a CSS selector; scrolled into view. A
  /// ref is checked first (`refPoint`): one that's stale or covered is refused rather than clicking what's there now.
  func point(of target: String, in browser: any BrowserHandle, page: TabSummary) async throws -> (x: Double, y: Double, label: String) {
    switch DewArguments.coordinates(target) {
    case .point(let x, let y): return (x, y, "\(Int(x)),\(Int(y))")
    case .unusable: throw Failure("\(target) isn't a usable point", code: 2)
    case .none: break
    }
    if target.hasPrefix("@") {
      guard let n = Int(target.dropFirst()), n > 0 else { throw Failure("\(target) isn't a ref: refs are @1, @2… from dew snapshot", code: 2) }
      return try usable(await refPoint(n, page: page, browser: browser), target)
    }
    let find = Self.finder(for: target)
    let script = """
      (() => {
        const found = \(find);
        if (!found) return null;
        \(Self.pageHelpers)
        // A label is clicked as its control is when that's a checkbox or radio, or drawn: its middle may be another
        // control it holds (a list in "Remind me [2] days before"). A hidden one's label is the label (a file input or a
        // list a page draws its own picker over: the label is what opens it).
        const drawnBox = e => { const b = e.getBoundingClientRect(); return sized(b) && (!e.checkVisibility || e.checkVisibility({ opacityProperty: true, visibilityProperty: true })); };
        const ctl = found.tagName === 'LABEL' ? found.control : null;
        const el = ctl && (checkable(ctl) || drawnBox(ctl)) ? ctl : found;
        // A checkbox or radio the page draws itself, or hidden by a box around it, is clicked where it shows: the input
        // or a label of it (`standIns`), as a click on its ref is; with nothing of it shown, nothing is.
        const hiddenCheckable = checkable(el) && unseen(el, styleOf(el), el.getBoundingClientRect());
        const target = hiddenCheckable ? standIns(el)[0] : el;
        if (!target) return { hidden: true };
        target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        const r = target.getBoundingClientRect();
        // No box (display:none, display:contents): its middle is the page's corner, and a click there would click
        // whatever is. A link with no box of its own whose picture is positioned out of it still takes the click there.
        if (!sized(r) && !landsOn(deepHit(r.left + r.width / 2, r.top + r.height / 2), target)) return { hidden: true };
        const at = target === el && !checkable(el) ? {} : hitPoint(el, target, 0, 0, viewportClip());
        // Never what a field holds or what's drawn masked: it may be a secret (a password, a PIN, an account number), and
        // this name is printed. A field goes by its label.
        const field = el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && !['button', 'submit', 'reset'].includes((el.type || '').toLowerCase()));
        const labels = el.labels ? [...el.labels].map(l => labelText(l, el)).join(' ') : '';
        // By characters: never half of an emoji.
        const name = Array.from(String(el.getAttribute('aria-label') || (field ? labels : textOf(el) || el.value) || el.tagName)
          .replace(/\\s+/g, ' ').trim()).slice(0, 60).join('');
        return { x: at.x !== undefined ? at.x : r.left + r.width / 2, y: at.y !== undefined ? at.y : r.top + r.height / 2, name };
      })()
      """
    // In Dew's isolated world: the target (a selector, `text=…`) is Dew Agent's words, and a page script that hooked
    // `querySelector` or a prototype could read it (a selector can carry what Dew Agent read).
    let answer = try await evaluateInDewWorld(browser, script) as? [String: Any]
    if answer?["hidden"] as? Bool == true { throw Failure("\(target) is hidden, so nothing was sent") }
    guard let found = answer, let x = found["x"] as? Double, let y = found["y"] as? Double else {
      throw Failure("nothing on the page matches \(target)")
    }
    return try usable((x, y, found["name"] as? String ?? target), target)
  }

  /// Where the page says something is. A page can say anything (a faked `getBoundingClientRect`), and a number past what an
  /// `Int` holds traps where the point is printed.
  private func usable(_ point: (x: Double, y: Double, label: String), _ target: String) throws -> (x: Double, y: Double, label: String) {
    guard point.x.isFinite, point.y.isFinite, abs(point.x) <= 1e9, abs(point.y) <= 1e9 else {
      throw Failure("the page puts \(target) where nothing can be clicked (\(point.x), \(point.y))")
    }
    return point
  }

  /// A JavaScript expression for the element a `text=…` or CSS `target` names.
  static func finder(for target: String) -> String {
    target.lowercased().hasPrefix("text=") ? textFinder(jsString(String(target.dropFirst(5)).lowercased()))
      : "document.querySelector(\(jsString(target)))"
  }

  /// The element `text=<want>` names (`want` a JS expression, lower case): what can be clicked before anything else, and
  /// the smallest match: a wrapper holds its children's text too, and clicking the middle of one would click whatever is
  /// there. One that isn't disabled comes before one that is (a shop's second, grayed-out Add to cart). An option of a
  /// drop-down list isn't shown until its list opens, so one comes before a part match. A pick's `text=` target is
  /// checked with the same rule (the agents' picker's script).
  static func textFinder(_ want: String) -> String {
    """
    (() => {
      const want = \(want);
      const clickable = [...document.querySelectorAll('a, button, [role=button], [role=link], [role=tab], [role=menuitem], input[type=submit], input[type=button], label, summary, [onclick]')];
      const everything = [...document.querySelectorAll('body *')];
      \(pageHelpers)
      // What it says, never what a field holds or what's drawn masked: text= can't be used to guess a secret. A field goes
      // by its label; a button by its value.
      const field = el => el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && !['button', 'submit', 'reset'].includes((el.type || '').toLowerCase()));
      const label = el => String(el.getAttribute('aria-label')
        || (field(el) ? (el.labels ? [...el.labels].map(l => labelText(l, el)).join(' ') : '')
          : el.tagName === 'LABEL' && el.control ? labelText(el, el.control) : textOf(el, Infinity) || el.value || ''))
        .replace(/\\s+/g, ' ').trim().toLowerCase();
      const area = el => { const r = el.getBoundingClientRect(); return r.width * r.height; };
      // Shown: drawn with a box, on the page, not see-through (by itself or a box round it).
      const shown = el => shownBox(el) && getComputedStyle(el).visibility !== 'hidden';
      // One that takes clicks before one only marked as off (`aria-disabled`, which may still answer a click) before one
      // the browser disables (`:disabled`, or anything `inert`); then the smallest; then the first.
      const offControl = el => (el.tagName === 'LABEL' && el.control) || el.closest('button, input, select, textarea, option, optgroup');
      const off = el => {
        const c = offControl(el);
        if ((c && c.matches(':disabled')) || el.closest('[inert]')) return 2;
        return ((c || el).getAttribute('aria-disabled') === 'true' || el.closest('[aria-disabled="true"]')) ? 1 : 0;
      };
      const smallest = (list, test) => list.filter(el => test(label(el)) && shown(el)).sort((a, b) => off(a) - off(b) || area(a) - area(b))[0];
      const exact = text => text === want, contains = text => text.includes(want);
      // An option shows only in its list: by its list, one the page hides left out; one that can be picked first.
      const options = [...document.querySelectorAll('select option')].filter(o => o.text.replace(/\\s+/g, ' ').trim().toLowerCase() === want
        && !o.hidden && getComputedStyle(o).display !== 'none' && shown(o.closest('select')));
      const pickable = o => { const s = o.closest('select'); return o.matches(':disabled') || s.matches(':disabled') || s.closest('[inert]') ? 1 : 0; };
      const option = options.sort((a, b) => pickable(a) - pickable(b))[0];
      return smallest(clickable, exact) || smallest(clickable, contains) || smallest(everything, exact) || option || smallest(everything, contains);
    })()
    """
  }

  /// What click, type and key share: the page awake, what stops them (`answering`), `--wait` and `--settled` after. The
  /// settle watch starts just before the first event (`send`), so it sees the requests the input starts, and a target that's
  /// refused never starts one; whatever fails after that ends it. First, a page the person has taken over is waited for
  /// (`waitForPerson`), and while the input runs the page is watched for their use (`acting`).
  func pageInput(_ args: DewArguments, _ send: @escaping @MainActor (any BrowserHandle, TabSummary, InputProgress) async throws -> Output) async throws -> Output {
    let page = try tab(args[option: "tab"], popups: true)
    try refuseUnderErrorCard(page)
    try await requireAgentAccess(to: page)
    let waited = try await waitForPerson(page)
    // The person may have taken the page to another site meanwhile.
    if waited != nil { try await requireAgentAccess(to: page) }
    let browser = try await browser(page)
    let before = popupsBefore(page)
    let output = Self.noting(waited: waited, try await acting(on: page, browser) {
      try await sendInput(args, page, browser, send)
    })
    return await notingOpenedPopups(output, on: page, before: before)
  }

  private func sendInput(_ args: DewArguments, _ page: TabSummary, _ browser: any BrowserHandle,
                         _ send: @escaping @MainActor (any BrowserHandle, TabSummary, InputProgress) async throws -> Output) async throws -> Output {
    let wait = try inputWait(args, page)
    let began = Date()
    let settles = args.has("settled")
    // A bad --timeout is refused before anything is sent.
    _ = try timeout(args)
    let progress = InputProgress()
    progress.timeoutGiven = args[option: "timeout"] != nil
    let readyWithin = progress.timeoutGiven ? try timeout(args) : Self.pageAnswersWithin
    progress.readyBy = began.addingTimeInterval(readyWithin)
    if settles { progress.settling = { [self] in try await beginSettling(page, browser) } }
    defer { progress.watch?.cancel() }
    defer { if let key = progress.clickKey { Task { @MainActor [self] in await releaseClick(key, in: browser) } } }
    if pageOnScreen(browser) { (progress.popupsInPage, progress.popupsTakenNow) = holdPopupsInPage(page, browser) }
    defer { if progress.popupsInPage { endPopupHold(page) } }
    return try await answering(page, input: progress) { [self] in
      try await wake(page, browser)
      // The page has the setting before any input: it travels on the same channel as this.
      if progress.popupsTakenNow { _ = try await evaluate(browser, "1") }
      // Only while the input goes to the page (not the wake, not the --wait).
      guardNativeLists(progress)
      // A little after the input too: the page asks for its menu apart from answering the input, one hop later.
      // Holds `self`: an account switch meanwhile replaces this instance, and a watch never turned off would close page
      // lists at any time.
      defer { Task { @MainActor in
        try? await Task.sleep(for: Self.nativeListWatchAfter)
        self.endNativeListGuard(progress)
      } }
      var output = try await send(browser, page, progress)
      if progress.nativeListsClosed > 0 {
        output.text += "\na drop-down list opened a menu outside the page, which was closed at once (it would wait for someone to "
          + "pick): dew select <list> <option> picks one"
        if var data = output.data as? [String: Any] {
          data["nativeListClosed"] = true
          output.data = data
        }
      }
      try await wait()
      if let watch = progress.watch {
        let output = try await settled(output, watch, args, began: began)
        return await notingNoEffect(output, watch, progress)
      }
      return output
    }
  }

  func click(_ args: DewArguments) async throws -> Output {
    guard let target = args.rest(from: 0) else { throw Failure("usage: dew click <@n | css | text=… | x,y>", code: 2) }
    let report = Self.clickReport
    return try await pageInput(args) { [self] browser, page, progress in
      // An option of a drop-down list has no place on the page to click: it's picked, as `dew select` does. (Not a ref or
      // a point: a closed list's options aren't on screen.)
      if DewArguments.coordinates(target) == .none, !target.hasPrefix("@"),
         let picked = try await pickOption(of: target, option: nil, in: browser, page: page, progress: progress) {
        report?.picked = true
        return picked
      }
      // A named target is pressed once it's actionable (`actionablePoint`); a point where it is.
      let ready: ReadyTarget?
      let point: (x: Double, y: Double, label: String)
      if DewArguments.coordinates(target) == .none {
        let found = try await actionablePoint(of: target, in: browser, page: page, progress: progress)
        ready = found
        point = (found.x, found.y, found.label)
      } else {
        ready = nil
        point = try await self.point(of: target, in: browser, page: page)
      }
      var said = "clicked \(point.label) at \(Int(point.x)),\(Int(point.y))"
      var data: [String: Any] = ["x": point.x, "y": point.y, "target": point.label]
      // The first look found it not ready: what it waited for, however short.
      if let ready, let why = ready.waitedFor {
        let state = ["disabled": "enabled", "hidden": "shown", "gone": "shown", "covered": "uncovered", "moving": "still"][why] ?? why
        said += " after waiting \(String(format: "%.1f", ready.waited)) s for it to be \(state)"
        data["waitedMs"] = Int((ready.waited * 1000).rounded())
        data["waitedFor"] = state
      }
      if ready?.ariaDisabled == true {
        said += " (it's marked aria-disabled)"
        data["ariaDisabled"] = true
      }
      var output = Output(said, data: data)
      if args.has("right") || args.has("double") {
        // Not a list's opening click.
      } else if let list = try await dropDownList(at: point, in: browser) {
        guard progress.popupsInPage || list.drawnInPage else {
          // A native menu would wait for someone to pick from it, and isn't in the page's screenshots.
          _ = try await evaluate(browser, "(() => { \(Self.pageHelpers) const s = deepHit(\(point.x), \(point.y))?.closest('select'); s && s.focus(); return 1 })()")
          let options = list.options.prefix(30).map { Self.jsString($0) }.joined(separator: ", ")
          return Output("didn't click \(point.label): it's a drop-down list, and its menu would open outside the page"
                          + ((try? app.runtime.engine.canKeepPopupsInPage) == true ? " (Dew isn't in front, or the page isn't showing)" : "")
                          + ". dew select \(target) <option> picks one (\(options))",
                        data: ["x": point.x, "y": point.y, "target": point.label, "list": list.data, "clicked": false])
        }
        output.text += "\nits list is open in the page: dew select \(target) <option>, or dew key down / enter, picks one (a click on a row of it doesn't)"
        data["list"] = list.data
        output.data = data
      }
      await showTarget(.click, at: point, in: browser, page: page)
      let button = args.has("right") ? "right" : "left"
      let count = args.has("double") ? 2 : 1
      let base: [String: any Sendable] = ["x": point.x, "y": point.y, "button": button, "pointerType": "mouse"]
      progress.pressing = true
      // The pointer first: moving onto a control can open a menu or draw a cover, and what the press then reaches is
      // looked at after it (`pressCheck`). The settle watch starts after it, so a hover's changes aren't the click's.
      try Task.checkCancellation()
      progress.started = true
      _ = try await browser.devToolsMethod("Input.dispatchMouseEvent", params: base.merging(["type": "mouseMoved", "button": "none"]) { $1 })
      try await startSettleWatch(progress)
      if let ready { await noteBeforePress(ready, in: browser) }
      let pagesBefore = (try? app)?.tabs.count
      for click in 1...count {
        if let ready, let why = try await pressCheck(ready, in: browser) {
          throw Failure(click == 1 ? "\(point.label) changed as the pointer reached it (\(why)). Nothing was pressed."
                                   : "Completed \(click - 1) of \(count) clicks on \(point.label). The second was not pressed (\(why)).")
        }
        // A password manager's menu can open under the pointer as it arrives (a field's hover): checked at the press. An
        // extension's frame that asked the person: the target is checked again after (they may have done anything).
        if try await refuseExtensionFrame(atX: point.x, y: point.y, in: browser), let ready, let why = try await pressCheck(ready, in: browser) {
          throw Failure(click == 1 ? "\(point.label) changed while Dew asked the person (\(why)). Nothing was pressed."
                                   : "Completed \(click - 1) of \(count) clicks on \(point.label). The next was not pressed (\(why)).")
        }
        // Counted as it goes, with nothing awaited between here and the event: a page that opens an alert on mousedown
        // holds this call until it's answered, and the press has reached it by then.
        try Task.checkCancellation()
        progress.presses += 1
        report?.pressed += 1
        // The page still the one allowed, right before the press (the frame check above can wait on DevTools).
        try refuseMovedPage(browser)
        _ = try await browser.devToolsMethod("Input.dispatchMouseEvent", params: base.merging(["type": "mousePressed", "clickCount": click]) { $1 })
        if click == count { progress.output = output }
        try await send(browser, "Input.dispatchMouseEvent", base.merging(["type": "mouseReleased", "clickCount": click]) { $1 }, progress: progress)
      }
      if let ready {
        let key = ready.key
        // A page it opened (a link to a new tab), or a dialog, is a change this page's watch doesn't see.
        progress.unchanged = { [self] in
          guard (try? app)?.tabs.count == pagesBefore, pageDialog(of: page) == nil else { return false }
          return await unchangedSincePress(key, in: browser)
        }
      }
      return output
    }
  }

  /// `output` of a settled click, saying so when Dew saw nothing change after the press: no request, no DOM change, and
  /// the address, scroll, focus and the control's state as before, while the watch had what it needed to count. The click
  /// still happened (exit 0): what it did is for a look at the page to say.
  func notingNoEffect(_ output: Output, _ watch: any PageSettling, _ progress: InputProgress) async -> Output {
    guard let unchanged = progress.unchanged, progress.presses > 0,
          let report = (output.data as? [String: Any])?["settled"] as? [String: Any],
          report["settled"] as? Bool == true, (report["requests"] as? Int ?? 1) == 0, (report["mutations"] as? Int ?? 1) == 0,
          (report["longRequests"] as? Int ?? 1) == 0, await watch.countedFromTheStart(), await unchanged() == true else { return output }
    var output = output
    output.text += "; Dew saw no change on the page: check it (dew snapshot) before saying it worked"
    if var data = output.data as? [String: Any] {
      data["noEffect"] = true
      output.data = data
    }
    return output
  }

  /// Picks an option of a drop-down list as a person picking from its list does: the option selected, then `input` and
  /// `change` on the list, focus left on it (its list closes if it was open). `option` nil: `target` is an option itself;
  /// nil comes back when it isn't one of a drop-down list's (a list box's rows are on the page, to click). Otherwise
  /// the option is found by value, then text, then part of its text.
  func pickOption(of target: String, option: String?, in browser: any BrowserHandle, page: TabSummary,
                  progress: InputProgress) async throws -> Output? {
    let want = option.map(Self.jsString) ?? "null"
    // A ref is checked as a click's is, then found at its point: into frames Dew can see into (an embedded form
    // builder's list, formsmarts.com's) and open shadow roots, as a click lands (`deepHit`).
    var find: String
    var at: (x: Double, y: Double, label: String)?
    let pointed = target.hasPrefix("@") || DewArguments.coordinates(target) != .none
    if pointed {
      let point = try await point(of: target, in: browser, page: page)
      find = "deepHit(\(point.x), \(point.y))"
      at = point
    } else {
      find = Self.finder(for: target)
    }
    // A click: is it an option of a closed drop-down list? Asked before anything is watched or sent (any other click goes
    // on to be pressed, with its own watch), and the option found is held, so the one checked is the one picked.
    var held = false
    // What Dew Agent's gate judged (not for a point: that's pressed where it is).
    let expect = DewArguments.coordinates(target) == .none ? Self.clickExpectation : nil
    if option == nil, !pointed {
      let key = "p" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
      // What the gate judged is where a click Dew Agent was allowed starts: the node it looked at.
      let start = expect.map { "(() => { const w = self.__dewGate && self.__dewGate.get(\(Self.jsString($0.pin))); const n = w && w.deref(); return n && n.isConnected ? n : null; })()" } ?? find
      let probe = """
        (() => {
          \(Self.pageHelpers)
          const el = \(start);
          const option = el && el.closest ? el.closest('option') : null;
          const select = option ? option.closest('select') : null;
          if (!select || select.multiple || select.size > 1) return false;
          (self.__dewClick || (self.__dewClick = {}))[\(Self.jsString(key))] = { el: option, select };
          return true;
        })()
        """
      guard try await evaluateInDewWorld(browser, probe) as? Bool == true else { return nil }
      progress.clickKey = key
      // The option held, while it's still in the list it was in.
      find = "(() => { const P = self.__dewClick && self.__dewClick[\(Self.jsString(key))]; return P && P.el.isConnected && P.el.closest('select') === P.select ? P.el : null; })()"
      held = true
    }
    let expectJS = expect.map { "{ print: \(Self.jsString($0.print)), pin: \(Self.jsString($0.pin)), sameNode: \($0.sameNode) }" } ?? "null"
    let script = """
      (() => {
        \(Self.pageHelpers)
        \(Self.gateFacts)
        const el = \(find);
        const want = \(want), held = \(held), expect = \(expectJS);
        if (!el) return want === null && !held ? null : { error: held ? 'gone' : 'missing' };
        const option = el.closest('option');
        const select = option ? option.closest('select') : el.closest('select');
        // Where a point lands in another site's frame: the <iframe> itself, as far as Dew can see.
        if (!select && (el.tagName === 'IFRAME' || el.tagName === 'FRAME')) return want === null ? null : { error: 'other site' };
        if (!select) return want === null ? null : { error: 'not a list' };
        if (want === null && (!option || select.multiple || select.size > 1)) return held ? { error: 'gone' } : null;
        // Still what Dew Agent's gate judged, or (allowed by the person) the very node they were asked about.
        if (expect) {
          const pinned = self.__dewGate && self.__dewGate.get(expect.pin);
          if ((expect.sameNode && (!pinned || pinned.deref() !== el)) || JSON.stringify(gateFacts(el)) !== expect.print) return { error: 'changed' };
        }
        const options = [...select.options];
        let pick = option;
        if (want !== null) {
          // By value, then its text or its label (what dew snapshot shows), then part of either. A name dew snapshot cut
          // short ("…") is matched by what's before the cut.
          const norm = s => String(s).replace(/\\s+/g, ' ').trim().toLowerCase();
          const names = o => [norm(o.text), norm(o.label)];
          const w = norm(want).replace(/\\s*…$/, '');
          pick = options.find(o => o.value === want) || options.find(o => names(o).includes(w)) || options.find(o => names(o).some(n => n.includes(w)));
          if (!pick) return { error: 'no option', options: options.map(o => o.text.trim()).slice(0, 50), count: options.length };
        }
        if (select.matches(':disabled') || pick.matches(':disabled') || select.closest('[inert]') || pick.closest('[inert]')) return { error: 'disabled', label: pick.text.trim() };
        if (pick.hidden || getComputedStyle(pick).display === 'none' || (want === null && !shownBox(select))) return { error: 'hidden', label: pick.text.trim() };
        // Focus leaving closes the list if it's open, as a person's pick does.
        if (select.ownerDocument.activeElement === select) select.blur();
        // A firm leave's hold (`PageFocusScripts.leaveField`) doesn't keep the pick out of the list.
        const fieldHold = (select.ownerDocument.defaultView || window).__dewFieldHold;
        if (fieldHold) fieldHold.endAll();
        select.focus();
        // The page's focus and blur handlers ran: still there, on, shown and (for Dew Agent) what was judged.
        if (!pick.isConnected || !select.isConnected || pick.closest('select') !== select || (held && (select.multiple || select.size > 1))) return { error: 'gone' };
        if (want === null && !shownBox(select)) return { error: 'hidden', label: pick.text.trim() };
        if (select.matches(':disabled') || pick.matches(':disabled') || select.closest('[inert]') || pick.closest('[inert]')) return { error: 'disabled', label: pick.text.trim() };
        if (pick.hidden || getComputedStyle(pick).display === 'none') return { error: 'hidden', label: pick.text.trim() };
        if (expect && JSON.stringify(gateFacts(el)) !== expect.print) return { error: 'changed' };
        const changed = !pick.selected;
        if (changed) {
          pick.selected = true;
          select.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
          select.dispatchEvent(new Event('change', { bubbles: true }));
        }
        return { value: pick.value, label: pick.text.trim(), index: pick.index, changed,
                 list: Array.from(String(select.getAttribute('aria-label') || (select.labels && select.labels[0] && labelText(select.labels[0], select)) || select.name || select.id || 'the list').replace(/\\s+/g, ' ').trim()).slice(0, 60).join('') };
      })()
      """
    // `dew select`: the list is shown before it's picked from. An option clicked is only known to be one after. A ref or a
    // point is shown from where it lands (into frames, the box offset by them); a selector or text= by what it finds.
    let list = "(() => { const el = \(find); return el && el.closest ? el.closest('select') || el : el; })()"
    func show() async {
      if let at { await showTarget(.select, at: at, in: browser, page: page) } else { await showTarget(.select, find: list, in: browser, page: page) }
    }
    if option != nil { await show() }
    try await startSettleWatch(progress)
    try Task.checkCancellation()
    // Not counted as sent before: a page that doesn't answer still gets `answering`'s limit.
    // In Dew's isolated world, as `point(of:)` finds targets: the target and the option are Dew Agent's words, and the page's
    // scripts mustn't read them. The events it sends still reach the page's own listeners.
    guard let result = try await evaluateInDewWorld(browser, script) as? [String: Any] else { return nil }
    progress.started = true
    if option == nil, result["error"] == nil { await show() }
    switch result["error"] as? String {
    case "missing": throw Failure("nothing on the page matches \(target)")
    case "gone": throw Failure("\(target) went from the page before it was picked, so nothing was picked")
    case "changed": throw Failure("\(target) changed while waiting, so nothing was picked")
    case "not a list": throw Failure("\(target) isn't a drop-down list (<select>)")
    case "other site": throw Failure("\(target) is in another site's frame, where dew select can't reach")
    case "no option":
      let shown = result["options"] as? [String] ?? []
      let more = ((result["count"] as? NSNumber)?.intValue ?? shown.count) - shown.count
      let options = shown.map(Self.jsString).joined(separator: ", ") + (more > 0 ? ", and \(more) more" : "")
      throw Failure("\(target) has no option \(Self.jsString(option ?? "")); it has \(options)")
    case "disabled": throw Failure("\(Self.jsString(result["label"] as? String ?? "")) can't be picked: it's disabled")
    case "hidden": throw Failure("\(Self.jsString(result["label"] as? String ?? "")) can't be picked: the page hides it")
    default: break
    }
    let label = result["label"] as? String ?? ""
    let changed = result["changed"] as? Bool ?? false
    let output = Output("picked \(Self.jsString(label)) in \(result["list"] as? String ?? "the list")" + (changed ? "" : " (it was picked already)"),
                        data: ["picked": label, "value": result["value"] ?? "", "index": result["index"] ?? 0, "changed": changed])
    progress.output = output
    return output
  }

  /// A drop-down list (a `<select>` showing one row) at a page point: what it shows and its options' texts.
  struct DropDownList {
    var label: String
    var options: [String]
    /// `appearance: base-select`: the page draws the list itself on any engine.
    var drawnInPage = false
    var data: [String: Any] { ["picked": label, "options": options] }
  }

  func dropDownList(at point: (x: Double, y: Double, label: String), in browser: any BrowserHandle) async throws -> DropDownList? {
    let script = """
      (() => {
        \(Self.pageHelpers)
        const s = deepHit(\(point.x), \(point.y))?.closest('select');
        if (!s || s.multiple || s.size > 1) return null;
        return { label: s.selectedOptions[0] ? s.selectedOptions[0].text.trim() : '', options: [...s.options].map(o => o.text.trim()),
                 drawnInPage: getComputedStyle(s).appearance === 'base-select' };
      })()
      """
    guard let found = try await evaluate(browser, script) as? [String: Any] else { return nil }
    return DropDownList(label: found["label"] as? String ?? "", options: found["options"] as? [String] ?? [],
                        drawnInPage: found["drawnInPage"] as? Bool ?? false)
  }

  func select(_ args: DewArguments) async throws -> Output {
    guard args.positionals.count >= 2, let target = args.positionals.first, let option = args.rest(from: 1) else {
      throw Failure("usage: dew select <@n | css | text=… | x,y> <option>", code: 2)
    }
    return try await pageInput(args) { [self] browser, page, progress in
      guard let output = try await pickOption(of: target, option: option, in: browser, page: page, progress: progress) else {
        throw Failure("\(target) isn't a drop-down list (<select>)")
      }
      return output
    }
  }

  // MARK: Popups in the page

  /// How long a page keeps drawing its popups after `dew` last acted on it: the next command of an agent's step finds
  /// the list it opened still in the page.
  static let popupsInPageFor: Duration = .seconds(3)

  /// The page draws `<select>` lists and other popups itself while `dew` acts on it (Chromium patch 0011,
  /// `BrowserHandle.keepPopupsInPage`): a native menu would wait in its own run loop until someone picks from it, and
  /// never shows in the page's screenshots. Until `popupsInPageFor` after the last `endPopupHold`. Returns whether the
  /// page does (false on an engine without the patch), and whether that began now.
  func holdPopupsInPage(_ summary: TabSummary, _ browser: any BrowserHandle) -> (held: Bool, takenNow: Bool) {
    let hold = popupHolds[summary.id] ?? PopupHold()
    hold.release?.cancel()
    hold.release = nil
    let takenNow = hold.users == 0 && popupHolds[summary.id] == nil
    if let held = hold.browser, held !== browser { held.keepPopupsInPage(false) }  // the page got a new browser
    guard browser.keepPopupsInPage(true) else {
      popupHolds[summary.id] = nil
      return (false, false)
    }
    hold.users += 1
    hold.browser = browser
    popupHolds[summary.id] = hold
    return (true, takenNow)
  }

  /// The in-page list is a window of its own at menu level, shown in front (Chromium's `PopupWindowMac`): only for a page
  /// the person can see, in a Dew that's in front, with the key window's focus. Elsewhere it would show over their other apps, or for a page they
  /// can't see, so lists aren't opened there (`dew select` picks).
  func pageOnScreen(_ browser: any BrowserHandle) -> Bool {
    if Self.popupsInPageAnywhere { return true }
    // An open in-page list's window doesn't take key (checked): the page's window stays key while it's open.
    guard NSApp.isActive, !NSApp.isHidden, let window = browser.view.window, window.isVisible, window.isKeyWindow,
          window.occlusionState.contains(.visible) else { return false }
    // And the page has the window's focus: the list's window takes the keys, which shouldn't be ones the person is typing
    // into another pane.
    return (window.firstResponder as? NSView)?.isDescendant(of: browser.view) == true
  }

  /// Tests: hold popups in the page whatever is on screen (what the in-page list does elsewhere).
  static var popupsInPageAnywhere = false

  func endPopupHold(_ summary: TabSummary) {
    guard let hold = popupHolds[summary.id] else { return }
    hold.users -= 1
    guard hold.users <= 0 else { return }
    hold.release = Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.popupsInPageFor)
      guard !Task.isCancelled, let self else { return }
      popupHolds[summary.id] = nil
      hold.browser?.keepPopupsInPage(false)
    }
  }

  // MARK: Native list menus

  /// While `dew` gives a page input, a page's own list menu (Chromium's `WebMenuRunner`: a `<select>` in an engine
  /// without patch 0011, in a page `dew` doesn't hold, or opened by a key) is closed as soon as it opens: it runs a
  /// nested run loop until someone picks from it, which the input's DevTools call would wait for. Dew's other menus
  /// are left alone.
  /// How long the watch stays on after an input was sent (a menu shows a hop after the input's answer).
  static let nativeListWatchAfter: Duration = .milliseconds(400)

  func guardNativeLists(_ progress: InputProgress) {
    nativeListGuards.append(progress)
    guard nativeListObserver == nil else { return }
    // The person's own presses and releases while the watch is on (DevTools input never reaches a local monitor).
    // Pointer action: none — the person's input stops what `dew` is doing
    personInputMonitor = NSEvent.addLocalMonitorForEvents(matching: DewNativeLists.personEvents) { [weak self] event in
      if event.windowNumber != 0 { MainActor.assumeIsolated { self?.personInputAt = event.timestamp } }
      return event
    }
    nativeListObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
      guard let self, let menu = note.object as? NSMenu, Self.isPageList(menu) else { return }
      // One the person opened (their click or key in a Dew page) is theirs.
      let event = NSApp.currentEvent.map { (type: $0.type, windowNumber: $0.windowNumber, timestamp: $0.timestamp) }
      let person = MainActor.assumeIsolated { self.personInputAt }
      guard DewNativeLists.closes(pressedMouseButtons: NSEvent.pressedMouseButtons, personInputAt: person, currentEvent: event,
                                  now: ProcessInfo.processInfo.systemUptime) else { return }
      MainActor.assumeIsolated { self.nativeListGuards.forEach { $0.nativeListsClosed += 1 } }
      // From inside its tracking loop, once it's up.
      let timer = Timer(timeInterval: 0.05, repeats: false) { _ in menu.cancelTracking() }
      RunLoop.main.add(timer, forMode: .common)
    }
  }

  func endNativeListGuard(_ progress: InputProgress) {
    nativeListGuards.removeAll { $0 === progress }
    guard nativeListGuards.isEmpty, let observer = nativeListObserver else { return }
    NotificationCenter.default.removeObserver(observer)
    nativeListObserver = nil
    if let monitor = personInputMonitor { NSEvent.removeMonitor(monitor) }
    personInputMonitor = nil
    personInputAt = nil
  }

  nonisolated static func isPageList(_ menu: NSMenu) -> Bool {
    menu.items.contains { item in
      item.action == NSSelectorFromString("menuItemSelected:") && item.target.map { NSStringFromClass(Swift.type(of: $0)) == "WebMenuRunner" } == true
    }
  }

  func type(_ args: DewArguments) async throws -> Output {
    guard let text = args.rest(from: 0) else { throw Failure("usage: dew type <text> [--into <@n | css>]", code: 2) }
    let output = Output("typed \(text.count) characters" + (args.has("submit") ? " and pressed Return" : ""), data: ["typed": text.count])
    return try await pageInput(args) { [self] browser, page, progress in
      if let into = args[option: "into"] {
        let point = try await point(of: into, in: browser, page: page)
        await showTarget(.type, at: point, in: browser, page: page)
        let base: [String: any Sendable] = ["x": point.x, "y": point.y, "button": "left", "clickCount": 1]
        try await send(browser, "Input.dispatchMouseEvent", base.merging(["type": "mousePressed"]) { $1 }, progress: progress)
        try await send(browser, "Input.dispatchMouseEvent", base.merging(["type": "mouseReleased"]) { $1 }, progress: progress)
      } else {
        await showTarget(.type, focus: true, in: browser, page: page)
      }
      if !args.has("submit") { progress.output = output }
      try await send(browser, "Input.insertText", ["text": text], progress: progress)
      if args.has("submit") {
        progress.output = output
        try await sendKey(DewKeys.parse("return")!, to: browser, progress: progress)
      }
      return output
    }
  }

  func key(_ args: DewArguments) async throws -> Output {
    guard let text = args.rest(from: 0) else { throw Failure("usage: dew key <keys> (enter, escape, tab, cmd+a, down)", code: 2) }
    // Several keys in one go: "down down enter".
    let combos = text.split(separator: " ").map(String.init)
    let shortcuts = combos.compactMap(DewKeys.parse)
    guard shortcuts.count == combos.count, !shortcuts.isEmpty else { throw Failure("\"\(text)\" isn't a key combination", code: 2) }
    let names = shortcuts.map(\.dewDescription)
    let output = Output("pressed \(names.joined(separator: " ")) in the page", data: ["keys": names])
    return try await pageInput(args) { [self] browser, page, progress in
      await showTarget(.keys, focus: true, in: browser, page: page)
      for (index, shortcut) in shortcuts.enumerated() {
        if index == shortcuts.count - 1 { progress.output = output }
        try await sendKey(shortcut, to: browser, progress: progress)
      }
      return output
    }
  }

  /// `Input.dispatchKeyEvent` down / up for a key combination, with the DOM key, code and key code a Mac keyboard
  /// gives; the editing shortcuts (⌘A, ⌘C…) carry their editor command, as Chrome's own key handling does.
  func sendKey(_ shortcut: Shortcut, to browser: any BrowserHandle, progress: InputProgress) async throws {
    let named: [ShortcutKey: (key: String, code: String, keyCode: Int, text: String?)] = [
      .return: ("Enter", "Enter", 13, "\r"), .tab: ("Tab", "Tab", 9, nil), .escape: ("Escape", "Escape", 27, nil),
      .delete: ("Backspace", "Backspace", 8, nil), .deleteForward: ("Delete", "Delete", 46, nil), .space: (" ", "Space", 32, " "),
      .leftArrow: ("ArrowLeft", "ArrowLeft", 37, nil), .upArrow: ("ArrowUp", "ArrowUp", 38, nil),
      .rightArrow: ("ArrowRight", "ArrowRight", 39, nil), .downArrow: ("ArrowDown", "ArrowDown", 40, nil),
      .home: ("Home", "Home", 36, nil), .end: ("End", "End", 35, nil), .pageUp: ("PageUp", "PageUp", 33, nil),
      .pageDown: ("PageDown", "PageDown", 34, nil),
    ]
    let m = shortcut.modifiers
    var modifiers = 0
    if m.contains(.option) { modifiers |= 1 }
    if m.contains(.control) { modifiers |= 2 }
    if m.contains(.command) { modifiers |= 4 }
    if m.contains(.shift) { modifiers |= 8 }
    var key: String, code: String, keyCode: Int, text: String?
    if let entry = named[shortcut.key] {
      (key, code, keyCode, text) = entry
    } else {
      let character = String(shortcut.key.character)
      key = m.contains(.shift) ? character.uppercased() : character
      let upper = character.uppercased()
      if let scalar = upper.unicodeScalars.first, upper.count == 1, ("A"..."Z").contains(upper) {
        code = "Key\(upper)"; keyCode = Int(scalar.value)
      } else if let digit = Int(character) {
        code = "Digit\(digit)"; keyCode = 48 + digit
      } else {
        code = ""; keyCode = Int(character.unicodeScalars.first?.value ?? 0)
      }
      text = key
    }
    // ⌘ / ⌃ combinations type nothing.
    if m.contains(.command) || m.contains(.control) { text = nil }
    var down: [String: any Sendable] = ["type": text == nil ? "rawKeyDown" : "keyDown", "modifiers": modifiers, "key": key, "code": code,
                                        "windowsVirtualKeyCode": keyCode, "nativeVirtualKeyCode": keyCode]
    if let text { down["text"] = text; down["unmodifiedText"] = text }
    if m == .command, let command = ["a": "selectAll", "c": "copy", "x": "cut", "v": "paste", "z": "undo"][String(shortcut.key.character)] {
      down["commands"] = [command]
    } else if m == [.command, .shift], shortcut.key.character == "z" {
      down["commands"] = ["redo"]
    }
    try await send(browser, "Input.dispatchKeyEvent", down, progress: progress)
    try await send(browser, "Input.dispatchKeyEvent", ["type": "keyUp", "modifiers": modifiers, "key": key, "code": code,
                                                       "windowsVirtualKeyCode": keyCode, "nativeVirtualKeyCode": keyCode], progress: progress)
  }

  func scroll(_ args: DewArguments) async throws -> Output {
    let page = try tab(args[option: "tab"], popups: true)
    try refuseUnderErrorCard(page)
    try await requireAgentAccess(to: page)
    let waited = try await waitForPerson(page)
    // The person may have taken the page to another site meanwhile.
    if waited != nil { try await requireAgentAccess(to: page) }
    let browser = try await browser(page)
    return Self.noting(waited: waited, try await acting(on: page, browser) { try await scroll(args, page, browser) })
  }

  private func scroll(_ args: DewArguments, _ page: TabSummary, _ browser: any BrowserHandle) async throws -> Output {
    let amount = args.positionals.first?.lowercased() ?? "600"
    let dy: Double?
    if amount == "top" || amount == "bottom" {
      dy = nil
    } else {
      guard let number = DewArguments.number(amount) else { throw Failure("usage: dew scroll [<dy> | top | bottom]", code: 2) }
      dy = number
    }
    let progress = InputProgress()
    let selector = args[option: "selector"]
    return try await answering(page, input: progress) { [self] in
      var scroller = "page"
      var position: [Int]
      if let dy {
        try await wake(page, browser)
        var x = 0.0, y = 0.0
        if let selector {
          (x, y, _) = try await point(of: selector, in: browser, page: page)
        } else if let size = try await evaluate(browser, "[innerWidth / 2, innerHeight / 2]") as? [Double], size.count == 2 {
          (x, y) = (size[0], size[1])
        }
        scroller = try await evaluate(browser, Self.scrollerScript(x: x, y: y, dy: dy)) as? String ?? "page"
        let reading = Self.scrollReading(of: scroller)
        let before = try await evaluate(browser, reading) as? [Int] ?? []
        try await send(browser, "Input.dispatchMouseEvent", ["type": "mouseWheel", "x": x, "y": y, "deltaX": 0, "deltaY": dy], progress: progress)
        // It moves a moment later: report where it stops, not where it was. A page with no window draws about once a second
        // and a wheel takes it a few of those, more on a busy Mac. The page may refuse to move, so it has a limit; what's
        // already at its end won't move at all.
        position = before
        let canMove = before.count == 3 && min(max(Double(before[0]) + dy, 0), Double(before[1]) - Double(before[2])) != Double(before[0])
        let limit: TimeInterval = !canMove ? 0 : browser.view.window == nil ? 10 : 1
        let started = Date()
        while Date().timeIntervalSince(started) < limit {
          try await Task.sleep(for: .milliseconds(50))
          let next = try await evaluate(browser, reading) as? [Int] ?? []
          if next == position, next.first != before.first { break }
          position = next
        }
      } else {
        if let selector {
          let (x, y, _) = try await point(of: selector, in: browser, page: page)
          scroller = try await evaluate(browser, Self.scrollerScript(x: x, y: y, dy: 0)) as? String ?? "page"
          if scroller == "frame" { throw Failure("\(selector) is a frame: dew scroll top and bottom can't reach inside one") }
        }
        progress.started = true
        let target = scroller == "page" ? "window" : Self.scrollerInPage
        let end = scroller == "page" ? "document.documentElement.scrollHeight" : "\(Self.scrollerInPage).scrollHeight"
        _ = try await evaluate(browser, "\(target).scrollTo({ top: \(amount == "top" ? "0" : end), behavior: 'instant' })")
        position = try await evaluate(browser, Self.scrollReading(of: scroller)) as? [Int] ?? []
      }
      guard position.count == 3 else {
        return Output(scroller == "frame" ? "scrolled inside a frame (dew can't see how far)" : "scrolled", data: scroller == "frame" ? ["scroller": "frame"] : [:])
      }
      var data: [String: Any] = ["scrollY": position[0], "scrollHeight": position[1], "viewportHeight": position[2]]
      if scroller != "page" { data["scroller"] = scroller }
      let text = scroller == "page" ? "scrolled to \(position[0]) of \(position[1])px (viewport \(position[2])px)"
        : "scrolled \(scroller) to \(position[0]) of \(position[1])px (\(position[2])px showing)"
      return Output(text, data: data)
    }
  }

  /// Where `scrollerScript` leaves what it found: a symbol, so nothing on the page changes or trips over it.
  static let scrollerInPage = "window[Symbol.for('dew.scroller')]"

  /// What a wheel at a point moves: the nearest thing under it that scrolls and has room that way (with `dy` 0, room either
  /// way), else the page. A long page's `scrollY` says nothing about a box inside it, and on a page whose content scrolls
  /// in a box it never changes. Answers `page`, `frame` (its own document, which this can't see into) or the box's name.
  static func scrollerScript(x: Double, y: Double, dy: Double) -> String {
    """
    (() => {
      const html = document.documentElement;
      let el = document.elementFromPoint(\(x), \(y));
      while (el && el.shadowRoot) {
        const inner = el.shadowRoot.elementFromPoint(\(x), \(y));
        if (!inner || inner === el) break;
        el = inner;
      }
      if (el && ['IFRAME', 'FRAME', 'EMBED', 'OBJECT'].includes(el.tagName)) return 'frame';
      for (; el && el !== html && el !== document.scrollingElement; el = el.parentElement || el.getRootNode().host) {
        // A body's overflow is the page's unless the root has its own.
        if (el === document.body && getComputedStyle(html).overflowY === 'visible') continue;
        const overflow = getComputedStyle(el).overflowY;
        if (overflow !== 'auto' && overflow !== 'scroll') continue;
        const most = el.scrollHeight - el.clientHeight;
        const room = \(dy) > 0 ? most - el.scrollTop : \(dy) < 0 ? el.scrollTop : most;
        if (room < 1) continue;
        \(scrollerInPage) = el;
        return el.tagName.toLowerCase() + (el.id ? '#' + el.id : '');
      }
      return 'page';
    })()
    """
  }

  /// Where `scroller` (from `scrollerScript`) is: [position, full height, height showing]. Nothing for a frame.
  static func scrollReading(of scroller: String) -> String {
    switch scroller {
    case "page": "[Math.round(scrollY), document.documentElement.scrollHeight, innerHeight]"
    case "frame": "[]"
    default: "(el => [Math.round(el.scrollTop), el.scrollHeight, el.clientHeight])(\(scrollerInPage))"
    }
  }
}
