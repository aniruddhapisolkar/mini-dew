import AppKit
import DewCore

/// `dew point`: an agent points something out to the person on a
/// page, as a box with a label, a note beside it, or a note with an arrow to it, drawn by Dew over the page
/// (`AgentPointOverlay`). `dew ask-human --point` puts one up with its question.
///
/// Where each is comes from the page, asked in Dew's own world, where the page's scripts can't see or change what it
/// reads: a small watcher there (`trackerScript`) measures the elements again when the page scrolls, zooms, resizes or
/// changes, at most once a frame, and hands their boxes to Dew through a binding only that world has
/// (`AgentPointWatch`). Into frames Dew can see into, their offsets added; an element in another site's frame can't be
/// named, but the frame itself can.
extension DewCommands {
  func pointOut(_ args: DewArguments) async throws -> Output {
    let caller = DewCaller.current
    let keys = caller?.allKeys ?? [.anonymous]
    if args.has("ui") {
      if args.has("clear") {
        let cleared = UIPointPlayer.shared.clear(keys)
        return Output(cleared == 0 ? "nothing to clear" : "cleared \(cleared)", data: ["cleared": cleared])
      }
      return try await pointAtUI(args)
    }
    let summary = try tab(args[option: "tab"])
    if args.has("clear") {
      let id = args.positionals.first
      var cleared = presence.pointingBook.entries(on: summary.id).filter { keys.contains($0.key) && (id == nil || $0.id == id) }.count
      presence.changePointings { $0.clear(id, on: summary.id, keys: keys) }
      if let id, cleared == 0 { throw Failure("nothing called \(id) is pointed out on this page by you") }
      // A plain --clear takes down the caller's point in Dew's own UI too.
      if id == nil { cleared += UIPointPlayer.shared.clear(keys) }
      return Output(cleared == 0 ? "nothing to clear" : "cleared \(cleared)", data: ["cleared": cleared])
    }
    guard let target = args.positionals.first else { return listPointings(summary, keys: keys) }
    try refuseUnderErrorCard(summary)
    try await requireAgentAccess(to: summary)
    // `--site`: the note names the page's site, Dew's words before the agent's (Dew Agent asks for it on a secret field
    // or a page it opened). In ASCII (punycode for an international name): a look-alike (аpple.com, with a Cyrillic а)
    // reads as xn--pple-43d.com. Foundation's host is already punycode; a Unicode one is turned into it here.
    if args.has("site"), args[option: "note"] == nil { throw Failure("--site goes with a --note", code: 2) }
    var spec = try pointing(args, label: args.positionals.count > 1 ? args.rest(from: 1) : nil, caller: caller)
    if args.has("site") {
      spec.site = summary.url.flatMap { $0.host(percentEncoded: false) }.map { host -> String in
        let ascii = host.unicodeScalars.allSatisfy(\.isASCII) ? host : (URL(string: "https://\(host)")?.host(percentEncoded: false) ?? host)
        return ascii.hasPrefix("www.") ? String(ascii.dropFirst(4)) : ascii
      }
    }
    let life = try Self.checked(AgentPointing.life(args[option: "for"]))
    if let id = args[option: "id"], !AgentPointing.isUsableID(id) {
      throw Failure("--id is up to 24 letters, digits, - or _", code: 2)
    }
    let browser = try await browser(summary)
    let placed = try await place(target, spec, id: args[option: "id"], page: summary, browser: browser, key: caller?.key ?? .anonymous,
                                 life: life, scroll: false)
    let what = spec.text.map { " \"\($0)\"" } ?? ""
    var text = "pointed out \(target)\(what) as \(placed.id) for \(Int(life)) s"
    if placed.offscreen { text += "\nit's out of view: a sign at the page's edge shows the way" }
    return Output(text, data: ["id": placed.id, "target": target, "style": spec.style.rawValue, "seconds": life, "replaced": placed.replaced,
                               "inView": !placed.offscreen])
  }

  /// What the arguments ask to draw (all but where).
  func pointing(_ args: DewArguments, label: String?, caller: DewCaller?) throws -> AgentPresence.Pointing {
    let note = args[option: "note"]
    if args.has("arrow"), note == nil { throw Failure("--arrow goes from a --note: dew point <target> --note \"text\" --arrow", code: 2) }
    if note != nil, label != nil { throw Failure("a label or a --note, not both", code: 2) }
    if args[option: "at"] != nil, note == nil { throw Failure("--at places a --note", code: 2) }
    var noteAt: CGPoint?
    if let at = args[option: "at"] {
      guard case .point(let x, let y) = DewArguments.coordinates(at) else { throw Failure("--at needs x,y in the page's CSS pixels", code: 2) }
      noteAt = CGPoint(x: x, y: y)
    }
    let text = try note.map { try Self.checked(AgentPointing.text($0, limit: AgentPointing.noteLimit, what: "note")) }
      ?? label.map { try Self.checked(AgentPointing.text($0, limit: AgentPointing.labelLimit, what: "label")) }
    return AgentPresence.Pointing(style: note == nil ? .box : args.has("arrow") ? .arrow : .note, text: text, agent: Self.author(caller),
                                  color: caller?.color, rect: nil, innerWidth: 1, noteAt: noteAt)
  }

  /// Who a note says it's from: the session or the agent, never "dew" (a note from a terminal or a program Dew doesn't
  /// know would read as Dew's own words).
  static func author(_ caller: DewCaller?) -> String {
    caller?.sessionTitle ?? caller?.agentName ?? "an agent"
  }

  static func checked<T>(_ result: Result<T, AgentPointing.TextProblem>) throws -> T {
    switch result {
    case .success(let value): return value
    case .failure(let problem): throw Failure(problem.description, code: 2)
    }
  }

  /// Finds `target` on the page, starts watching it there and puts the pointing up. `scroll`: brought into view first.
  /// Its id is taken in the list before the page is asked (two at once get two ids; the watcher files the box under it),
  /// with nothing to draw until the page has answered; it's taken back if the page has nothing there, and the answer is
  /// dropped if it was taken down meanwhile (a new document, Stop, `--clear`).
  func place(_ target: String, _ spec: AgentPresence.Pointing, id: String?, page: TabSummary, browser: any BrowserHandle,
             key: AgentCallerKey, life: TimeInterval?, question: UUID? = nil, scroll: Bool) async throws
    -> (id: String, replaced: Bool, offscreen: Bool) {
    let find = try Self.pointFinder(target)
    var placeholder = spec
    placeholder.pending = true
    var added: Result<AgentPresence.PointingBook.Added, AgentPresence.PointingBook.Refusal> = .failure(.full)
    presence.changePointings { added = $0.add(placeholder, id: id, on: page.id, key: key, life: life, question: question, now: Date()) }
    let slot: AgentPresence.PointingBook.Added
    switch added {
    case .success(let reserved): slot = reserved
    case .failure(.notYours): throw Failure("\(id ?? "") is another agent's on this page: pick another --id")
    case .failure(.full): throw Failure("\(AgentPointing.perPage) things are pointed out on this page already: dew point --clear takes yours down")
    }
    // Taken back on any way out but the last; the page's watch goes with the last one on the page (`pointingsEnded`).
    var done = false
    defer { if !done { presence.changePointings { $0.undo(slot, on: page.id) } } }
    let answer: [String: Any]
    do {
      let context = try await dewWorld(browser)
      try await AgentPointWatch.start(on: page.id, browser: browser, context: context)
      answer = try await evaluate(browser, Self.trackerScript + "; __dewPoint.add(\(Self.jsString(slot.id)), \(find), \(scroll))",
                                  inContext: context) as? [String: Any] ?? [:]
    }
    guard answer["found"] as? Bool == true else {
      throw Failure(answer["message"] as? String ?? "nothing on the page matches \(target)")
    }
    var item = spec
    Self.apply(answer, to: &item, id: slot.id)
    var kept = false
    presence.changePointings { kept = $0.update(slot.id, on: page.id, serial: slot.serial) { $0 = item } }
    guard kept else {
      AgentPointWatch.drop([slot.id], on: page.id, browser: browser)
      throw Failure("it was taken down before it showed (the page changed, or it was cleared or stopped meanwhile)")
    }
    done = true
    presence.pointerStepsAside(on: page.id, for: key)
    let offscreen = item.rect.map { rect in
      var facts = item.facts
      facts.pageFrame = browser.dockedPageRect
      let box = AgentCursorGeometry.viewRect(rect, facts: facts, viewWidth: browser.view.bounds.width)
      return AgentPointingLayout.offView(box, view: browser.view.bounds.size) != nil
    } ?? true
    return (slot.id, slot.replaced != nil, offscreen)
  }

  /// A watcher's answer (`{iw, vs, vx, vy, rects: {id: [x, y, w, h] | null}}`) into an item.
  static func apply(_ answer: [String: Any], to item: inout AgentPresence.Pointing, id: String) {
    func number(_ key: String) -> Double? { (answer[key] as? NSNumber)?.doubleValue }
    item.innerWidth = number("iw") ?? item.innerWidth
    item.visualScale = number("vs") ?? 1
    item.visualOffset = CGPoint(x: number("vx") ?? 0, y: number("vy") ?? 0)
    item.rect = rect((answer["rects"] as? [String: Any])?[id])
    item.lineEnd = lineEnd((answer["rects"] as? [String: Any])?[id])
  }

  static func rect(_ value: Any?) -> CGRect? {
    guard let r = value as? [NSNumber], r.count == 4 || r.count == 5 else { return nil }
    return CGRect(x: r[0].doubleValue, y: r[1].doubleValue, width: r[2].doubleValue, height: r[3].doubleValue)
  }

  /// Where what follows the element on its line ends (a fifth number), in the same CSS pixels.
  static func lineEnd(_ value: Any?) -> Double? {
    guard let r = value as? [NSNumber], r.count == 5 else { return nil }
    return r[4].doubleValue
  }

  typealias PointingEntry = AgentPresence.PointingBook.Entry

  /// The caller's own on the page: another agent's are its business (and the page may be one this caller can't use).
  func listPointings(_ summary: TabSummary, keys: Set<AgentCallerKey>) -> Output {
    let entries = presence.pointings(on: summary.id).filter { keys.contains($0.key) && !$0.item.pending }
    let now = Date()
    // The caller's point in Dew's own UI, if one is up (`dew point --ui`), first.
    let ui = UIPointPlayer.shared.book.entries.filter { keys.contains($0.key) }
    let uiRows = ui.map { entry -> [String: Any] in
      ["id": "ui", "anchor": entry.anchor, "style": entry.note ? "note" : "box", "text": orNull(entry.text),
       "seconds": max(0, Int(entry.until.timeIntervalSince(now).rounded()))]
    }
    let uiLines = ui.map { "ui  \($0.anchor)\($0.text.map { " \"\($0)\"" } ?? ""), \(max(0, Int($0.until.timeIntervalSince(now).rounded()))) s left" }
    guard !entries.isEmpty else {
      if !ui.isEmpty { return Output(uiLines.joined(separator: "\n"), data: uiRows) }
      return Output("you have nothing pointed out on this page", data: [[String: Any]]())
    }
    let rows = uiRows + entries.map { (entry: PointingEntry) -> [String: Any] in
      ["id": entry.id, "style": entry.item.style.rawValue, "text": orNull(entry.item.text), "by": entry.item.agent,
       "seconds": orNull(entry.until.map { max(0, Int($0.timeIntervalSince(now).rounded())) }), "withQuestion": entry.question != nil,
       "inPage": entry.item.rect != nil]
    }
    let lines: [String] = entries.map { (entry: PointingEntry) -> String in
      let left = entry.until.map { "\(max(0, Int($0.timeIntervalSince(now).rounded()))) s left" } ?? "until the question is answered"
      return "\(entry.id)  \(entry.item.style.rawValue)\(entry.item.text.map { " \"\($0)\"" } ?? "")  by \(entry.item.agent), \(left)"
    }
    return Output((uiLines + lines).joined(separator: "\n"), data: rows)
  }

  /// A JavaScript description of what `target` names, for the watcher: a ref, a CSS selector or `text=…` (found again if
  /// the page replaces it), a point (the element there), or an area `x,y,w,h` (the page's CSS pixels, moving with it).
  static func pointFinder(_ target: String) throws -> String {
    let parts = target.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
    if parts.count == 4, parts.allSatisfy({ $0 != nil }) {
      let n = parts.map { $0! }
      guard n[2] >= 1, n[3] >= 1 else { throw Failure("\(target): an area needs a width and height of 1 or more", code: 2) }
      return "{ area: [\(n[0]), \(n[1]), \(n[2]), \(n[3])] }"
    }
    switch DewArguments.coordinates(target) {
    case .point(let x, let y): return "{ point: [\(x), \(y)] }"
    case .unusable: throw Failure("\(target) isn't a usable point", code: 2)
    case .none: break
    }
    if target.hasPrefix("@") {
      guard let n = Int(target.dropFirst()), n > 0 else { throw Failure("\(target) isn't a ref: refs are @1, @2… from dew snapshot", code: 2) }
      return "{ ref: \(n), name: \(jsString(target)) }"
    }
    return "{ find: () => \(finder(for: target)), name: \(jsString(target)) }"
  }

  /// The watcher, made once per document in Dew's world (`__dewPoint`): `add(id, what, scroll)` finds the element and
  /// answers with every box; afterwards it calls `__dewPointMoved` with them whenever the page moves (`AgentPointWatch`).
  /// Boxes are in the top document's CSS pixels (frame offsets added); null while the element isn't shown.
  static let trackerScript = #"""
    self.__dewPoint || (self.__dewPoint = (() => {
      const items = new Map();
      let queued = false, timer = null;
      // Windows whose scrolling and changes are watched; forgotten when the last pointing goes, so the next is watched
      // again (listeners are the same function each time: adding one twice adds it once).
      let watchedWindows = new WeakSet();
      const sizes = new ResizeObserver(() => soon());
      const changes = new MutationObserver(() => soon());
      const origin = fe => {
        const r = fe.getBoundingClientRect(), cs = getComputedStyle(fe);
        return { x: r.left + fe.clientLeft + parseFloat(cs.paddingLeft), y: r.top + fe.clientTop + parseFloat(cs.paddingTop) };
      };
      const offset = el => {
        let x = 0, y = 0, win = el.ownerDocument.defaultView;
        for (let i = 0; win && win !== self && i < 10; i++) {
          let fe = null;
          try { fe = win.frameElement; } catch (e) { return null; }
          if (!fe) return null;
          const o = origin(fe); x += o.x; y += o.y;
          win = fe.ownerDocument.defaultView;
        }
        return { x, y };
      };
      const watchWindow = win => {
        if (!win || watchedWindows.has(win)) return;
        watchedWindows.add(win);
        win.addEventListener('scroll', soon, { capture: true, passive: true });
        win.addEventListener('resize', soon, { passive: true });
        if (win.visualViewport) { win.visualViewport.addEventListener('scroll', soon); win.visualViewport.addEventListener('resize', soon); }
        changes.observe(win.document, { subtree: true, childList: true, attributes: true, characterData: false });
        try { if (win.frameElement) watchWindow(win.frameElement.ownerDocument.defaultView); } catch (e) {}
      };
      // An element that left the page is looked for again (a CSS or text= target the page re-rendered), at most once a
      // second: a text= search reads the whole page.
      const resolve = item => {
        if (item.el && item.el.isConnected) return item.el;
        if (!item.what.find) return null;
        const now = Date.now();
        if (item.searched && now - item.searched < 1000) return null;
        item.searched = now;
        const el = item.what.find();
        if (el) { item.el = el; sizes.observe(el); watchWindow(el.ownerDocument.defaultView); }
        return el;
      };
      const boxOf = item => {
        if (item.area) { const [x, y, w, h] = item.area; return [x - scrollX, y - scrollY, w, h]; }
        const el = resolve(item);
        if (!el) return null;
        const shown = el.checkVisibility ? el.checkVisibility({ opacityProperty: true, visibilityProperty: true }) : true;
        const r = el.getBoundingClientRect();
        if (!shown || r.width < 1 || r.height < 1) return null;
        const o = offset(el);
        if (!o) return null;
        const end = lineEnd(el, r);
        return end ? [r.left + o.x, r.top + o.y, r.width, r.height, end + o.x] : [r.left + o.x, r.top + o.y, r.width, r.height];
      };
      // Where what follows a heading on its line ends (Wikipedia's "[edit]"), when something does: a note or tag beside
      // it goes past that. Headings only; the pieces after it in its parent, each at most 48 px after the last, while
      // they stay on its line, 400 px at most.
      const lineEnd = (el, r) => {
        const heading = 'h1, h2, h3, h4, h5, h6, [role=heading]';
        if (!el.matches(heading) && !(el.parentElement && el.parentElement.matches(heading))) return null;
        const range = el.ownerDocument.createRange();
        let end = r.right;
        // Each piece's own boxes (one that wraps has one per line): the ones on the heading's line count.
        walk: for (let node = el.nextSibling; node; node = node.nextSibling) {
          range.selectNode(node);
          for (const q of range.getClientRects()) {
            if (q.width < 1) continue;
            if (q.bottom <= r.top + 1 || q.top >= r.bottom - 1 || q.left - end >= 48) break walk;
            end = Math.max(end, Math.min(q.right, r.right + 400));
          }
        }
        return end > r.right + 1 ? end : null;
      };
      const measure = () => {
        const vv = self.visualViewport, rects = {};
        for (const [id, item] of items) rects[id] = boxOf(item);
        return { iw: innerWidth, vs: vv ? vv.scale : 1, vx: vv ? vv.offsetLeft : 0, vy: vv ? vv.offsetTop : 0, rects };
      };
      const send = () => {
        queued = false;
        if (!items.size || typeof __dewPointMoved !== 'function') return;
        try { __dewPointMoved(JSON.stringify(measure())); } catch (e) {}
      };
      function soon() { if (!queued && items.size) { queued = true; requestAnimationFrame(send); } }
      const find = what => {
        if (what.area) return { area: [what.area[0] + scrollX, what.area[1] + scrollY, what.area[2], what.area[3]] };
        let el = null;
        if (what.ref) {
          const R = self.__dew, ref = R && R.refs.get(what.ref);
          el = ref && ref.deref();
          if (!el || !el.isConnected) return { message: what.name + " isn't on the page now: dew snapshot again for a fresh ref" };
        } else if (what.point) {
          const [x, y] = what.point;
          el = document.elementFromPoint(x, y);
          for (let i = 0; el && i < 20; i++) {
            if (el.shadowRoot) { const d = el.shadowRoot.elementFromPoint(x, y); if (d && d !== el) { el = d; continue; } }
            if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
              let doc = null; try { doc = el.contentDocument; } catch (e) {}
              if (doc) { const o = origin(el), d = doc.elementFromPoint(x - o.x, y - o.y); if (d) { el = d; continue; } }
            }
            break;
          }
          if (!el || el === document.documentElement || el === document.body) return { message: 'nothing at ' + x + ',' + y + ': point at an element, or give an area x,y,w,h' };
        } else {
          el = what.find();
          if (!el) return { message: 'nothing on the page matches ' + what.name };
        }
        return { el };
      };
      return {
        add(id, what, scroll) {
          const found = find(what);
          if (found.message) return { found: false, message: found.message };
          const item = { what, el: found.el || null, area: found.area || null };
          items.set(id, item);
          watchWindow(self);
          if (item.el) { sizes.observe(item.el); watchWindow(item.el.ownerDocument.defaultView); }
          if (scroll && item.el) item.el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          if (!timer) timer = setInterval(soon, 500);
          return Object.assign({ found: true }, measure());
        },
        remove(id) {
          const item = items.get(id);
          if (item && item.el) sizes.unobserve(item.el);
          items.delete(id);
          if (!items.size) { clearInterval(timer); timer = null; changes.disconnect(); watchedWindows = new WeakSet(); }
          return items.size;
        },
        clear() { for (const id of [...items.keys()]) this.remove(id); return 0; },
        ids() { return [...items.keys()]; },
      };
    })())
    """#
}

/// A page's watcher for what's pointed out on it: the binding `__dewPointMoved` in Dew's world, and the DevTools events
/// it sends, filed into `AgentPresence`. One per page while anything is up there; removing a pointing tells the page's
/// watcher to drop it, and the last one ends the watch.
///
/// Only calls from Dew's own world count (the context ids Dew got for it, `allow`): a `dew cdp` client can't make a
/// world of that name (`ScopedCDPPolicy`), and one it made under another name and gave the binding to isn't Dew's.
@MainActor
final class AgentPointWatch {
  static let binding = "__dewPointMoved"
  private static var watches: [UUID: AgentPointWatch] = [:]

  let page: UUID
  private weak var browser: (any BrowserHandle)?
  private var observation: AnyObject?
  /// Dew's world's contexts on the page (a new document gets a new one).
  private(set) var contexts: Set<Int> = []

  private init(page: UUID, browser: any BrowserHandle) {
    self.page = page; self.browser = browser
  }

  /// Watches the page (once), taking binding calls from `context`, Dew's world in its top document.
  static func start(on page: UUID, browser: any BrowserHandle, context: Int) async throws {
    if let watch = watches[page], watch.browser === browser {
      watch.contexts.insert(context)
      return
    }
    watches[page]?.end()
    let watch = AgentPointWatch(page: page, browser: browser)
    watch.contexts = [context]
    watches[page] = watch
    AgentPresence.shared.pointingsEnded = { page in watches[page]?.end() }
    // Only Dew's world gets it, in every document from now on: the page never sees it.
    _ = try await browser.devToolsMethod("Runtime.addBinding", params: ["name": binding, "executionContextName": ScopedCDPPolicy.dewWorld])
    watch.observation = browser.observeDevToolsEvents { [weak watch] method, params in
      guard method == "Runtime.bindingCalled", params["name"] as? String == binding, let watch,
            let context = (params["executionContextId"] as? NSNumber)?.intValue, watch.accepts(context),
            let payload = params["payload"] as? String,
            let answer = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return }
      watch.moved(answer)
    }
  }

  /// Whether a binding call from `context` is Dew's own.
  func accepts(_ context: Int) -> Bool { contexts.contains(context) }

  private func moved(_ answer: [String: Any]) {
    let presence = AgentPresence.shared
    func number(_ key: String) -> Double? { (answer[key] as? NSNumber)?.doubleValue }
    guard let width = number("iw"), width > 0, let rects = answer["rects"] as? [String: Any] else { return }
    let ids = Set(presence.pointings(on: page).map(\.id))
    // The page's watcher still has some Dew took down (time, clear): it drops them.
    let gone = Set(rects.keys).subtracting(ids)
    if !gone.isEmpty, let browser { Self.drop(gone, on: page, browser: browser) }
    let mine = rects.filter { ids.contains($0.key) }
    presence.pointingsMoved(on: page, rects: mine.mapValues(DewCommands.rect), lineEnds: mine.mapValues(DewCommands.lineEnd),
                            innerWidth: width, visualScale: number("vs") ?? 1,
                            visualOffset: CGPoint(x: number("vx") ?? 0, y: number("vy") ?? 0))
  }

  /// Tells the page's watcher to drop these.
  static func drop(_ ids: Set<String>, on page: UUID, browser: any BrowserHandle) {
    let list = ids.map { DewCommands.jsString($0) }.joined(separator: ", ")
    Task { await inDewWorld(browser, "self.__dewPoint && [\(list)].forEach(id => __dewPoint.remove(id))") }
  }

  /// Runs a line in Dew's world of the page's top document (where the watcher is), ignoring what it says.
  static func inDewWorld(_ browser: any BrowserHandle, _ expression: String) async {
    let tree = DewCommands.object((try? await browser.devToolsMethod("Page.getFrameTree", params: [:])) ?? "{}")
    guard let frame = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else { return }
    let world = DewCommands.object((try? await browser.devToolsMethod("Page.createIsolatedWorld", params: ["frameId": frame, "worldName": ScopedCDPPolicy.dewWorld])) ?? "{}")
    guard let context = (world["executionContextId"] as? NSNumber)?.intValue else { return }
    DewWorldContexts.shared.note(context, in: browser)
    _ = try? await browser.devToolsMethod("Runtime.evaluate", params: ["expression": expression, "contextId": context])
  }

  /// Nothing's up on the page any more.
  func end() {
    observation = nil
    if Self.watches[page] === self { Self.watches[page] = nil }
    guard let browser else { return }
    Task { await Self.inDewWorld(browser, "self.__dewPoint && __dewPoint.clear()") }
  }

  /// The page's watch, for tests.
  static func watch(on page: UUID) -> AgentPointWatch? { watches[page] }
}

