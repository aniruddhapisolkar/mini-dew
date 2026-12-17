import AppKit
import DewCore

/// The agent's pointer on a page and the person taking the page over: where an agent is about to act (`cursors`, drawn
/// by `AgentCursorOverlay` in Dew's own layer over the page, never in the page), and pages the person is using, where
/// an agent's next command
/// waits until the page is the agent's again (`pauses`, `AgentTakeover`).
extension AgentPresence {
  /// What an agent last pointed at on a page, in the page view's points (top left).
  struct Cursor: Equatable {
    typealias Kind = AgentCursorKind
    var kind: Kind
    /// Where the pointer's tip goes; nil for keys and typing with nowhere given (only the box shows).
    var point: CGPoint?
    /// The element's box; nil when there's none to show (a frame Dew can't see into, or most of the page).
    var target: CGRect?
    /// The page view's size then (`dew screenshot --page --cursor` scales by it).
    var viewSize: CGSize
    var color: AgentColor?
    var label: String
    /// Counts up on every point, so the box shows again for the same element.
    var serial: Int
  }

  /// Who acts on a page, for its marker.
  struct Actor {
    var label: String
    var color: AgentColor?
  }

  /// How a wait on a paused page ended.
  enum PauseEnd: Equatable {
    /// The page is the agent's again: Resume agent, or the pointer left (a pause it alone made).
    case handedBack
    case timedOut
    /// The person stopped this agent.
    case stopped
    /// This agent's session ended.
    case sessionEnded
    case pageClosed
  }

  struct PauseWaiter {
    let key: AgentCallerKey
    let continuation: CheckedContinuation<PauseEnd, Never>
  }

  /// An agent's input command on a page begins: the page is watched for the person's own use (`AgentTakeoverWatch`).
  func agentActing(on tabID: UUID, view: NSView, key: AgentCallerKey, label: String, color: AgentColor?) {
    takeover.agentBegan(on: tabID, key: key)
    actors[tabID, default: [:]][key] = Actor(label: label, color: color)
    pageViews[tabID] = WeakView(view: view)
    takeoverWatch.update()
  }

  func agentDone(on tabID: UUID) {
    takeover.agentEnded(on: tabID, now: Date())
    takeoverWatch.update()
  }

  /// The agent is about to act here: its pointer and the element's box show (until the marker goes).
  func point(on tabID: UUID, _ cursor: Cursor) {
    var cursor = cursor
    cursor.serial = (cursors[tabID]?.serial ?? 0) + 1
    if cursor.point == nil { cursor.point = cursors[tabID]?.point }
    cursors[tabID] = cursor
    // Kept for `--cursor` while the page is open.
    if let pageIsOpen { pointed = pointed.filter { pageIsOpen($0.key) } }
    pointed[tabID] = cursor
  }

  func isPaused(_ tabID: UUID) -> Bool { pauses[tabID] != nil }

  /// Waits while the person has the page, up to `limit`, as `key` (nothing when the page is the agent's). Returns at once
  /// (`.stopped`) on cancellation.
  func waitWhilePaused(_ tabID: UUID, key: AgentCallerKey, label: String, color: AgentColor?, limit: TimeInterval) async -> PauseEnd {
    guard isPaused(tabID) else { return .handedBack }
    let id = UUID()
    actors[tabID, default: [:]][key] = Actor(label: label, color: color)
    takeover.beginWaiting(on: tabID, key: key)
    defer { takeover.endWaiting(on: tabID, key: key) }
    let timer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(limit))
      if !Task.isCancelled { self?.endWait(id, on: tabID, .timedOut) }
    }
    defer { timer.cancel() }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<PauseEnd, Never>) in
        // Handed back meanwhile, or given up already.
        guard isPaused(tabID) else { return continuation.resume(returning: .handedBack) }
        guard !Task.isCancelled else { return continuation.resume(returning: .stopped) }
        pauseWaiters[tabID, default: [:]][id] = PauseWaiter(key: key, continuation: continuation)
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.endWait(id, on: tabID, .stopped) }
    }
  }

  private func endWait(_ id: UUID, on tabID: UUID, _ end: PauseEnd) {
    pauseWaiters[tabID]?.removeValue(forKey: id)?.continuation.resume(returning: end)
    if pauseWaiters[tabID]?.isEmpty == true { pauseWaiters[tabID] = nil }
  }

  /// Ends the waits on a page: all of them, or only those of `keys`.
  private func endWaits(on tabID: UUID, _ end: PauseEnd, of keys: Set<AgentCallerKey>? = nil) {
    for (id, waiter) in pauseWaiters[tabID] ?? [:] where keys?.contains(waiter.key) ?? true { endWait(id, on: tabID, end) }
  }

  /// The person hands the page back (Resume agent on its marker).
  func resumePage(_ tabID: UUID) {
    takeover.resume(tabID, now: Date())
    handedBack([tabID])
    takeoverWatch.update()
    onChange?()
  }

  private func handedBack(_ pages: [UUID]) {
    syncPauses()
    for tabID in pages {
      endWaits(on: tabID, .handedBack)
      // Its marker goes as after any command, unless one is running.
      if let mark = marks[tabID], mark.running == 0 { removeMarkLater(tabID) }
      // Its pop-ups' markers, held while it was paused.
      for (browser, opener) in popupOpeners where opener == tabID && popupMarks[browser]?.running == 0 { removePopupMarkLater(browser) }
    }
  }

  /// The person used a watched page: it's theirs until it's handed back.
  func personUsed(_ input: AgentTakeover<AgentCallerKey>.Input, on tabID: UUID?) {
    guard let paused = takeover.person(input, on: tabID, now: Date()) else { return }
    tookOver(paused)
  }

  func pointer(at location: CGPoint, over tabID: UUID?, from source: AgentTakeover<AgentCallerKey>.PointerSource = .sampled) {
    guard let paused = takeover.pointer(at: location, over: tabID, now: Date(), from: source) else { return }
    tookOver(paused)
  }

  private func tookOver(_ tabID: UUID) {
    syncPauses()
    showPausedMarker(tabID)
    onChange?()
  }

  /// A paused page's marker says so (with Resume agent), as the agent whose turn it is: back if it had gone since the
  /// agent's last command.
  private func showPausedMarker(_ tabID: UUID) {
    guard let key = pauses[tabID], marks[tabID]?.key != key, let actor = actors[tabID]?[key] else { return }
    marks[tabID] = PageMark(key: key, label: actor.label, color: actor.color, running: marks[tabID]?.running ?? 0)
  }

  /// Ends what has run out, and what's on pages that closed.
  func expireTakeovers() {
    for tabID in takeover.watched(now: Date()) {
      if pageIsOpen?(tabID) == false {
        // Closed (or waiting in undo): what waited on it hears so.
        takeover.forget(tabID)
        endWaits(on: tabID, .pageClosed)
        marks[tabID] = nil
        cursors[tabID] = nil
      }
      // A page that only left the person's window (another page in front, a mini-window) stays theirs: they may be
      // copying something to finish what they started there. A pause the pointer alone made ends as the pointer is off it.
    }
    handedBack(takeover.expire(now: Date()))
    let watched = takeover.watched(now: Date())
    for tabID in pageViews.keys where !watched.contains(tabID) { pageViews[tabID] = nil; actors[tabID] = nil }
    syncPauses()
  }

  /// Stop, or a session's end: those agents' waits end so (their commands were canceled, or have nowhere to act), and
  /// their pauses with them, unless another agent waits on the page: it stays paused, as that one's.
  func stopTakeovers(of keys: Set<AgentCallerKey>, _ end: PauseEnd) {
    for tabID in pauseWaiters.keys { endWaits(on: tabID, end, of: keys) }
    let ended = takeover.stopped(keys)
    syncPauses()
    for tabID in ended {
      cursors[tabID] = nil
      if marks[tabID].map({ keys.contains($0.key) && $0.running == 0 }) == true { marks[tabID] = nil }
    }
    for tabID in pauses.keys { showPausedMarker(tabID) }
  }

  func syncPauses() {
    let now = takeover.pausedBy
    if pauses != now { pauses = now }
  }

  var watchedPageViews: [(UUID, NSView)] {
    takeover.watched(now: Date()).compactMap { id in pageViews[id]?.view.map { (id, $0) } }
  }
}

/// Watches the pages agents are acting on for the person's own use, only while there are any (nothing runs otherwise):
/// the pointer moving over one (sampled `rate` times a second, which works whether or not Dew is in front, and from the
/// mouse-moved events Dew gets), and clicks, scrolls and keys in one (a local event monitor: the agent's own input goes
/// through DevTools, never through AppKit, so it's never taken for the person's, nor is what `dew ui` posts:
/// `WindowInput.isOwn`).
@MainActor
final class AgentTakeoverWatch {
  static let rate: Double = 15
  private unowned let presence: AgentPresence
  private(set) var timer: Timer?
  private var monitor: Any?

  init(presence: AgentPresence) { self.presence = presence }

  func update() {
    let any = !presence.takeover.watched(now: Date()).isEmpty
    if any, timer == nil { start() } else if !any, timer != nil { stop() }
  }

  private func start() {
    presence.takeover.pointerUnknown()
    let timer = Timer(timeInterval: 1 / Self.rate, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    // Pointer action: agent-takeover
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                                          .keyDown]) { [weak self] event in
      MainActor.assumeIsolated { self?.saw(event) }
      return event
    }
    tick()
  }

  private func stop() {
    timer?.invalidate()
    timer = nil
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  private func tick() {
    presence.expireTakeovers()
    presence.pointer(at: NSEvent.mouseLocation, over: pageUnderPointer())
    update()
  }

  private func saw(_ event: NSEvent) {
    guard !WindowInput.isOwn(event), let window = event.window else { return }
    switch event.type {
    case .keyDown:
      guard let responder = window.firstResponder as? NSView else { return }
      presence.personUsed(.keys, on: presence.watchedPageViews.first { responder.isDescendant(of: $0.1) }?.0)
    case .mouseMoved:
      presence.pointer(at: window.convertPoint(toScreen: event.locationInWindow), over: page(at: event.locationInWindow, in: window),
                       from: .event)
    case .scrollWheel:
      presence.personUsed(.scroll, on: page(at: event.locationInWindow, in: window))
    default:
      presence.personUsed(.click, on: page(at: event.locationInWindow, in: window))
    }
  }

  /// The watched page under the pointer: the window in front there is Dew's, and what's hit there is the page itself (not
  /// Dew's controls over it, such as the marker's Resume agent).
  func pageUnderPointer() -> UUID? {
    let location = NSEvent.mouseLocation
    var number = 0
    // Past Dew's own click-through windows there (a toast, a hover card).
    for _ in 0..<4 {
      number = NSWindow.windowNumber(at: location, belowWindowWithWindowNumber: number)
      guard number > 0, let window = NSApp.window(withWindowNumber: number) else { return nil }
      if !window.ignoresMouseEvents { return page(at: window.convertPoint(fromScreen: location), in: window) }
    }
    return nil
  }

  func page(at point: NSPoint, in window: NSWindow) -> UUID? {
    let pages = presence.watchedPageViews.filter { $0.1.window === window && !$0.1.isHiddenOrHasHiddenAncestor }
    guard !pages.isEmpty, let content = window.contentView else { return nil }
    let hit = (content.superview ?? content).hitTest(point)   // from the frame view, as a click goes (the toast layer)
    return pages.first { page in
      page.1.bounds.contains(page.1.convert(point, from: nil)) && hit.map { $0.isDescendant(of: page.1) } == true
    }?.0
  }
}
