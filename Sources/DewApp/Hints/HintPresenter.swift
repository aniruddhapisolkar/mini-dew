import AppKit
import DewCore
import Observation

// The glue between Tips' model and its cards. `HintSystem` says what to show: `card` (a hint) or `tourCard` (the tour),
// each for one main window. Every main window has a presenter (`HintOverlayView` in the app's root view): it shows its
// window's card in a `HintPanel` beside the control the card is about, keeps it there while the window moves and
// resizes, has the card's shadow, circle and arrow drawn in the window (`HintSpotlightView`), and tells the system what
// became of the card. The presenter tells its card and its spotlight what changed, with whether it moves.

@MainActor
final class HintPresenter {
  /// What a window shows: one teaching surface at a time, the tour before a hint.
  enum Content: Equatable {
    case hint(HintCardModel)
    case tour(TourCardModel)

    /// The same card, whatever changed on it (its keys, `mastered`).
    func isSameCard(as other: Content) -> Bool {
      switch (self, other) {
      case (.hint(let a), .hint(let b)): a.token == b.token
      case (.tour(let a), .tour(let b)): a.step == b.step
      default: false
      }
    }

    var anchor: HintAnchorID? {
      switch self {
      case .hint(let model): model.anchor
      case .tour(let model): model.anchor
      }
    }

    var isTour: Bool { if case .tour = self { true } else { false } }
    /// The walkthrough's last card, "You're all set!".
    var isFinale: Bool { if case .tour(let model) = self { model.step == .finale } else { false } }

    /// The ring's and the line's color: the accent, or the tour step's.
    @MainActor
    func color(_ palette: Palette) -> NSColor {
      if case .tour(let model) = self { model.step.color(palette) } else { palette.accent }
    }

    /// The same drawing: what the card shows, but whether it's mastered (the ✓ plays on the card that's up).
    func drawsSame(as other: Content) -> Bool {
      switch (self, other) {
      case (.hint(var a), .hint(var b)):
        a.mastered = false
        b.mastered = false
        return a == b
      default: return self == other
      }
    }

    /// What VoiceOver is told when the card appears: its title and its words, key caps spelled out.
    var announcement: String {
      let (title, parts): (String, [HintTextPart]) = switch self {
      case .hint(let model): (model.title, model.bodyParts)
      case .tour(let model): (model.title, model.bodyParts)
      }
      let words = parts.map { part in
        switch part {
        case .text(let text), .emphasis(let text): text
        case .keys(let keys): keys.joined(separator: " ")
        case .icon(let name): name == "done" ? "check mark" : "More"
        }
      }.joined()
      return "\(title). \(words)"
    }
  }

  /// The card on screen (its panel is up), where it is, and where its entrance or exit has got to.
  private(set) var content: Content?
  private(set) var placement: HintPlacement?
  private(set) var stage: HintStage = .hidden
  /// Goes up with every new card: its line and ring draw in afresh.
  private(set) var connectorSerial = 0
  /// The tour moved on, and its card waits where it is while the window changes for the next step (the row opening,
  /// another workspace, Dew Agent's panel), its buttons faded; then it glides (`glide`). One thing moves at a time: the
  /// window, then the card, then its circle and line, so the eye has one place to follow.
  private(set) var holding = false
  /// The card is on its way to the next step's place: its circle and line wait for it to land.
  private(set) var gliding = false
  private var glideSerial = 0
  /// The clear room the card's panel keeps once it has glided (`glide`); nil: its own, for its entrance.
  private var keptRoom: HintRoom?
  /// How long the circle and line wait before they draw: after a card comes in, its settle; after a glide, a breath.
  private(set) var connectorLead: Duration = HintConnectorTiming.lead

  /// Checks only (`HintChecks.enabled`: an automated run with the test harness, Debug and ReleaseE2E; a published build
  /// reads and keeps none of these): more clear room round the card; the room the shown card's panel has; the presenter
  /// that last put a card up (weak: a test sees it go with its window); and what VoiceOver was told, in order.
  static var extraRoom: CGFloat = 0
  private(set) static var shownRoom = HintRoom()
  private(set) static weak var lastShown: HintPresenter?
  static var announced: [String] = []
  /// Checks: what this presenter is doing, in a line.
  var debugState: String {
    let shown: String = switch content {
    case .tour(let model)?: "tour \(model.step.rawValue) result \(model.result ?? "-")"
    case .hint(let model)?: "hint \(model.token)"
    case nil: "none"
    }
    return "content \(shown), stage \(stage), holding \(holding), gliding \(gliding), placement \(placement.map { "\($0.card)" } ?? "none"), "
      + "panel \(panel.map { "\($0.frame) visible \($0.isVisible) alpha \($0.alphaValue)" } ?? "none"), "
      + "restWait \(restWait != nil), wanted \(Self.describe(wanted)); trail: \(HintChecks.trail.joined(separator: " | "))"
  }

  /// Checks: a card in a few words.
  private static func describe(_ content: Content?) -> String {
    switch content {
    case .tour(let model)?: "tour \(model.step.rawValue)\(model.result == nil ? "" : " result")"
    case .hint(let model)?: "hint \(model.token)"
    case nil: "none"
    }
  }

  private func note(_ what: @autoclosure () -> String) {
    guard HintChecks.enabled else { return }
    HintChecks.note("p\(app?.window?.windowNumber ?? 0) \(what()) [shown \(Self.describe(content)) stage \(stage)]")
  }
  /// Checks: the page's frame in the window (from its top left), as the cards are placed over it.
  var pageArea: CGRect { page }
  /// Checks: how often this presenter looks at its card's control now (nil: not at all).
  var tickInterval: TimeInterval? { ticker?.timeInterval }

  /// The window's drawing: told each change (`HintSpotlightView`).
  weak var spotlight: HintSpotlightView?
  private weak var app: AppState?
  private var page: CGRect = .zero
  /// The system whose cards this presenter watches itself (`watchCards`), as well as hearing of them from the overlay.
  private weak var watched: HintSystem?
  /// Goes up with every watch begun and with `close()`: an older watch still armed (it stays so until the cards next
  /// change) ends there, so a presenter closed and used again keeps one watch.
  private var watchGeneration = 0
  /// Goes up with every card put up and every one taken down: a card's entrance plays for that card only.
  private var entrances = 0
  private var panel: HintPanel?
  private var hosting: HintHostingView?
  private var measured: (content: Content, size: CGSize)?
  private var ticker: Timer?
  /// When the card's place last changed (uptime): a while after, the ticker slows down.
  private var lastMoved: TimeInterval = 0
  /// What VoiceOver was last told of: each hint and each tour step is said once, however often its card comes back.
  /// A step is said again only when its words ask for another control (`TourCardModel.asks`: the closed sidebar's
  /// button and then the step's own control too) or Hop's way back: not for a count in its words changing, or its
  /// control going out of sight and back.
  private enum Said: Equatable {
    case hint(epoch: Int, token: Int)
    case tour(TourStep, asks: HintAnchorID?, away: Bool, rowOpen: Bool)
  }
  private var said: Said?
  private var exit: Task<Void, Never>?
  /// The pointer is on the card. The card owns it then: the page under the card gets no moves, so no
  /// hover and no pointer of its own through the glass (the window's mouse shield, `AppState.updateMouseShield`).
  private var hovering = false {
    didSet {
      guard hovering != oldValue, let app else { return }
      app.pointerOnHintCard = hovering
      app.updateMouseShield()
    }
  }
  private var shownAt: Date?
  /// Hints that ended here (answered, mastered, their control gone): never shown again, by token, for the engine those
  /// tokens are of (`HintSystem.tokenEpoch`).
  private var ended: Set<Int> = []
  private var endedEpoch = 0
  private var observers: [NSObjectProtocol] = []
  private var inFullScreenTransition = false
  /// When the last tour card went (uptime), and the wait before the next comes in (`tourRest`).
  private var tourGoneAt: TimeInterval?
  private var restWait: Task<Void, Never>?
  /// The rest between a tour card that went (a modal came over it) and the next (s): long enough to see one go before
  /// the next comes. From one step to the next the card glides instead (`glide`).
  static let tourRest: TimeInterval = 0.35
  /// Since when the card has held for the next step (uptime), and the next step's card and place as last seen, since
  /// when they have stayed the same.
  private var holdStart: TimeInterval?
  private var settling: (content: Content, placement: HintPlacement, since: TimeInterval)?
  /// The next step's control has to stay put this long before the card goes to it: the window's change is over.
  static let settleTime: TimeInterval = 0.15
  /// The least a card holds before it goes: to a new step (the window's own change), within a step (the sidebar's next
  /// part, the other half of a hop).
  static let leastHoldForStep: TimeInterval = 0.4
  static let leastHoldInStep: TimeInterval = 0.25
  /// The longest the card holds: a control that never settles (an animation that keeps going), or a next card that
  /// never comes, doesn't keep it.
  static let holdLimit: TimeInterval = 1.5
  /// The walkthrough's end: one band of light across the window per `finaleSweep` (`TourFinaleSweep`).
  private(set) var finaleSweep = 0

  private var isLeaving: Bool { stage == .leaving || stage == .mastered || stage == .home }

  // MARK: What to show

  /// The system's cards or the page's frame changed: show, change or take down this window's card.
  func update(app: AppState, page: CGRect) {
    self.app = app
    self.page = page
    note("update, wanted \(Self.describe(wanted))")
    watchCards()
    refreshChrome()
    // The page's frame moves with the sidebar and the window: the card's control is on the move.
    if content != nil {
      lastMoved = ProcessInfo.processInfo.systemUptime
      startTicker(.fast)
    }
    reconcile()
  }

  /// The window's content went away (signed out, the window closed): the card goes with it, at once, and so do its
  /// panel and the panel's view.
  func close() {
    watched = nil
    watchGeneration += 1
    exit?.cancel()
    restWait?.cancel()
    restWait = nil
    if case .hint(let model) = content, !ended.contains(model.token) {
      ended.insert(model.token)
      app?.hints?.cardEnded(token: model.token, .withdrawn, visibleFor: shownAt.map { Date().timeIntervalSince($0) } ?? 0)
    }
    takeDown(looksAgain: false)
    panel?.contentView = nil
    hosting = nil
    panel = nil
  }

  /// Every change of the system's cards is looked at, whatever the overlay passes on. One never came through it: told
  /// the Workspaces card had gone (Lazy Search over it), the presenter took it down, the tour moved on to Ask Dew a
  /// moment later, and the overlay passed on nothing more (its card stayed down with the tour waiting on it, about 1 run
  /// in 4 of the four-playable-steps spec, 2026-11-26; why the overlay didn't isn't known). Nothing else looks while no
  /// card is up.
  private func watchCards() {
    guard let hints = app?.hints, watched !== hints else { return }
    watched = hints
    watchGeneration += 1
    watch(hints, generation: watchGeneration)
  }

  private func watch(_ hints: HintSystem, generation: Int) {
    withObservationTracking {
      _ = hints.card
      _ = hints.tourCard
    } onChange: { [weak self, weak hints] in
      // (Told before the change is made: looked at once it has been.)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, let hints, self.watchGeneration == generation else { return }
          self.watch(hints, generation: generation)
          self.note("cards changed, wanted \(Self.describe(self.wanted))")
          self.reconcile()
        }
      }
    }
  }

  /// What this window should show now: the tour's card when it's this window's and not hidden, else a hint's.
  private var wanted: Content? {
    guard let app, let hints = app.hints, let number = app.window?.windowNumber else { return nil }
    if let tour = hints.tourCard, tour.windowNumber == number, !tour.hidden { return .tour(tour) }
    if let card = hints.card, card.windowNumber == number, !ended.contains(card.token) { return .hint(card) }
    return nil
  }

  private func reconcile() {
    guard !isLeaving else {
      if stage == .mastered || stage == .home, case .hint(let model) = content, app?.hints?.card?.token != model.token {
        exit?.cancel()
        takeDown()
      }
      return
    }
    if let epoch = app?.hints?.tokenEpoch, epoch != endedEpoch {
      endedEpoch = epoch
      ended = []
    }
    if case .tour = said, app?.hints?.tourCard == nil, !holdsForNextStep { said = nil }
    if gliding { return }
    switch (content, wanted) {
    case (nil, nil):
      return
    case (nil, let next?):
      // A tour card right after another: a short rest with no card between them.
      if next.isTour, let gone = tourGoneAt {
        let wait = Self.tourRest - (ProcessInfo.processInfo.systemUptime - gone)
        if wait > 0 {
          guard restWait == nil else { return }
          note("rest \(String(format: "%.3f", wait)) before \(Self.describe(next))")
          restWait = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled else { return }
            self.restWait = nil
            self.note("rest over, wanted \(Self.describe(self.wanted))")
            self.reconcile()
          }
          return
        }
      }
      present(next)
    case (_?, nil):
      // Between two steps (the next card not made yet, or waiting for its control while the window changes): the card
      // holds where it is.
      if holdsForNextStep { return hold(next: nil) }
      // The system took it back (a quiet moment began, the tour ended): nobody's choice, nothing to report.
      endHold()
      leave()
    case (.tour(let shown)?, .tour(let model)?) where shown != model:
      // A step done: its card says what happened in place of what to do, where it is (Lazy Search's comes back on its
      // own: its card was down while the box was up).
      if shown.step == model.step, shown.result == nil, model.result != nil {
        endHold()
        content = .tour(model)
        replace(redraw: true, fadesWords: true)
        // VoiceOver hears what happened and that the tour waits for them.
        announce(Self.resultAnnouncement(model.result ?? ""))
        return
      }
      // The tour moved on (the next step, the sidebar's next part, the other half of a hop): the card waits for the
      // window to settle, then goes there as one card.
      hold(next: .tour(model))
    case (let current?, let next?):
      guard current.isSameCard(as: next) else { return leave() }
      guard current != next else {
        endHold()
        return replace()
      }
      // The same card pointing at another control (the sidebar step's next part): its circle and arrow draw again there.
      if current.anchor != next.anchor { connectorSerial += 1 }
      content = next
      if case .hint(let model) = next, model.mastered {
        goHome(model)
      } else {
        replace(redraw: true)
      }
    }
  }

  // MARK: Showing

  private func present(_ next: Content) {
    note("present \(Self.describe(next))")
    guard let app, let window = app.window else { return }
    guard let placement = place(next, in: window) else {
      if case .hint(let model) = next {
        ended.insert(model.token)
        app.hints?.cardNotPresented(token: model.token)
      }
      return
    }
    exit?.cancel()
    endHold()
    self.placement = placement
    keptRoom = nil
    content = next
    connectorLead = HintConnectorTiming.lead
    stage = .hidden
    connectorSerial += 1
    hovering = false
    showPanel(on: window, app: app)
    lastMoved = ProcessInfo.processInfo.systemUptime
    startTicker(.fast)
    shownAt = Date()
    if HintChecks.enabled { Self.lastShown = self }
    if case .hint(let model) = next { app.hints?.cardPresented(token: model.token) }
    announceOnce(next)
    guard app.preferences.enableAnimations else {
      setStage(.shown, animated: false)
      return
    }
    // The card is drawn once as it starts (larger, clear), then comes in. (Not a card that has gone meanwhile, or another
    // one since: a card taken down in its first moment was left `shown` with nothing up.)
    entrances += 1
    let entering = entrances
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(30))
      guard let self, self.stage == .hidden, self.content != nil, self.entrances == entering else { return }
      self.setStage(.shown, animated: true)
    }
  }

  /// The stage changed: the card and its shadow move to it together.
  private func setStage(_ next: HintStage, animated: Bool) {
    stage = next
    hosting?.card?.setStage(next, animated: animated)
    spotlight?.sync(animated: animated)
  }

  /// VoiceOver hears the card: it never takes the keyboard, so nothing else would say it's there. Once per hint, and per
  /// tour step and the control its words ask for (the sidebar's next part, Set Up with Dew's New chat and then its
  /// prompt) or Hop's way back. Not each time the card comes back on screen or its control does, or a count in its
  /// words changes (Set Up's pages).
  private func announceOnce(_ next: Content) {
    let saying: Said = switch next {
    case .hint(let model): .hint(epoch: endedEpoch, token: model.token)
    case .tour(let model): .tour(model.step, asks: model.asks, away: model.away, rowOpen: model.rowOpen)
    }
    guard saying != said else { return }
    said = saying
    announce(next.announcement)
  }

  private func announce(_ words: String) {
    guard let window = app?.window, !words.isEmpty else { return }
    if HintChecks.enabled { Self.announced.append(words) }
    NSAccessibility.post(element: window, notification: .announcementRequested,
                         userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
  }

  /// What VoiceOver hears when a step's result shows: what happened, and that Next (or Return) goes on.
  static func resultAnnouncement(_ result: String) -> String {
    "\(result). Press Return, or Next, to go on."
  }

  // MARK: From one step to the next

  /// The tour card on screen stays up between two steps: the tour is running and its next card isn't made yet, or waits
  /// for its control to come into sight (the row opening, the workspace changing). Not when something covers it (a
  /// modal, Lazy Search, another app): it goes then, as it always has. Only once the tour has moved on (Next, Show me,
  /// the step done, the sidebar's next part, the other half of a hop): the same card waiting for its own control (a
  /// list scrolled it away) or Tips switched off go at once.
  private var holdsForNextStep: Bool {
    guard case .tour(let shown)? = content, stage == .shown, let app, let hints = app.hints, hints.isTourRunning else { return false }
    if let holdStart, ProcessInfo.processInfo.systemUptime - holdStart > Self.holdLimit { return false }
    guard let card = hints.tourCard else { return hints.tourStep != nil && hints.tourStep != shown.step }
    guard card.windowNumber == app.window?.windowNumber, card.hidden, card.waiting else { return false }
    return card.step != shown.step || card.title != shown.title || card.bodyParts != shown.bodyParts || card.waitingForWorkspaceRow
  }

  /// Holds the card where it is, its buttons faded, until the next step's card (`next`) has a place that has stayed
  /// the same for `settleTime`: then it glides there. Looked at again on every tick meanwhile.
  private func hold(next: Content?) {
    guard let app, let window = app.window, stage == .shown else {
      endHold()
      return next.map(present) ?? leave()
    }
    let now = ProcessInfo.processInfo.systemUptime
    if holdStart == nil {
      holdStart = now
      holding = true
      syncMoving()
      startTicker(.fast)
    }
    let overdue = now - (holdStart ?? now) > Self.holdLimit
    guard let next else {
      if overdue {
        endHold()
        leave()
      }
      return
    }
    guard let target = place(next, in: window) else {
      endHold()
      return leave()
    }
    // What the window does for the next step (the row opening, a workspace sliding in, the sidebar's parts going back
    // into the list) takes a moment even where the control itself doesn't move: a new step waits at least that long.
    let nextStep: TourStep? = if case .tour(let model) = next { model.step } else { nil }
    let shownStep: TourStep? = if case .tour(let model)? = content { model.step } else { nil }
    let least = nextStep == shownStep ? Self.leastHoldInStep : Self.leastHoldForStep
    if let settling, settling.content == next, settling.placement == target {
      if (now - settling.since >= Self.settleTime && now - (holdStart ?? now) >= least) || overdue { glide(to: next, target) }
    } else {
      settling = (next, target, now)
    }
  }

  private func endHold() {
    holdStart = nil
    settling = nil
    guard holding else { return }
    holding = false
    syncMoving()
  }

  /// The card's buttons fade and take no press while it holds or glides (`TourCardView(moving:)`); its shadow, circle and
  /// line in the window step out meanwhile (`HintSpotlightView`).
  private func syncMoving(animated: Bool = true) {
    hosting?.card?.setMoving(holding || gliding, animated: animated)
    spotlight?.sync(animated: animated)
  }

  /// The card goes to the next step's place as one card (0.35–0.55 s, longer the further it goes): it takes the next
  /// step's size where it is, in a panel big enough for either card, its words crossfading in its one glass; then the
  /// panel moves, keeping its size, so nothing in it moves but with it (before, the card's size and its shadow
  /// had moved on one clock, the panel on another, and drifted apart). Its shadow in the window waits for it to land,
  /// and so do the circle and line. Reduce Motion or animations off: no move, the card fades out, and back in at its
  /// new place.
  private func glide(to next: Content, _ target: HintPlacement) {
    guard let app, let window = app.window, let panel else { return present(next) }
    endHold()
    note("glide to \(Self.describe(next))")
    let from = placement ?? target
    // The panel's clear room stays what it is now for as long as this card is up, so the card never shifts inside its
    // panel when its size changes (the room was for its entrance, which is over).
    keptRoom = room
    content = next
    announceOnce(next)
    let animates = app.preferences.enableAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    gliding = true
    glideSerial += 1
    let serial = glideSerial
    connectorLead = HintConnectorTiming.afterGlide
    hosting?.hitPath = nil
    let current: @MainActor () -> Bool = { [weak self] in self?.gliding == true && self?.glideSerial == serial }
    // Once, by the animation's end or, should AppKit not say (a window on a desktop that isn't shown), by the clock.
    let landed: @MainActor () -> Void = { [weak self] in
      guard let self, current() else { return }
      self.placement = target
      self.gliding = false
      self.connectorSerial += 1
      self.applyFrame(in: window)
      self.syncMoving()
      self.lastMoved = ProcessInfo.processInfo.systemUptime
      self.startTicker(.fast)
      self.reconcile()
    }
    let distance = hypot(target.card.minX - from.card.minX, target.card.minY - from.card.minY)
    let time = animates ? min(0.55, max(0.35, 0.3 + Double(distance) / 2400)) : 0.24
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(Int(time * 1000) + 150))
      guard let self, current() else { return }
      if !animates { self.panel?.alphaValue = 1 }
      landed()
    }
    guard animates else {
      // The old card stays as it is while it fades out; the next one is put in at its own place, and fades in there.
      syncMoving(animated: false)
      // Reduce Motion or animations off: one crossfade, out at the old place and in at the new (as designed: Motion's
      // factor is 1 here).
      NSAnimationContext.runAnimationGroup({ context in
        context.duration = Motion.duration(0.12)
        panel.animator().alphaValue = 0
      }, completionHandler: { [weak self] in
        MainActor.assumeIsolated {
          guard let self, current() else { return }
          self.placement = target
          // (Straight there: `applyFrame` waits for the glide to end, and the card would come back where it was, then
          // jump. `landed` puts its click area back.)
          panel.setFrame(self.panelFrame(card: target.card, in: window), display: false)
          self.layoutCard(fadesWords: false)
          panel.displayIfNeeded()
          // The same crossfade, in.
          NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.duration(0.12)
            panel.animator().alphaValue = 1
          }, completionHandler: { MainActor.assumeIsolated { landed() } })
        }
      })
      return
    }
    // The next step's size, where the card is now, in a panel that holds either card.
    var staged = target
    staged.card.origin = from.card.origin
    let both = CGSize(width: max(from.card.width, target.card.width), height: max(from.card.height, target.card.height))
    placement = staged
    panel.setFrame(panelFrame(card: CGRect(origin: from.card.origin, size: both), in: window), display: false)
    layoutCard(fadesWords: true)
    syncMoving(animated: false)
    panel.displayIfNeeded()
    NSAnimationContext.runAnimationGroup({ context in
      // motion: the tour's card glides to the next step (one place for the eye)
      context.duration = time
      context.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
      context.allowsImplicitAnimation = true
      panel.animator().setFrame(panelFrame(card: CGRect(origin: target.card.origin, size: both), in: window), display: true)
    }, completionHandler: { MainActor.assumeIsolated { landed() } })
  }

  /// Where `content` goes in `window`, or nil when a hint's control isn't in sight.
  private func place(_ content: Content, in window: NSWindow) -> HintPlacement? {
    guard let view = window.contentView else { return nil }
    let size = view.bounds.size
    let m = HintCardMetrics.self
    var bounds = CGRect(origin: .zero, size: size).insetBy(dx: m.margin, dy: m.margin)
    if let screen = window.screen {
      let visible = window.convertFromScreen(screen.visibleFrame)
      let onScreen = CGRect(x: visible.minX, y: size.height - visible.maxY, width: visible.width, height: visible.height)
        .insetBy(dx: m.margin, dy: m.margin)
      if bounds.intersects(onScreen) { bounds = bounds.intersection(onScreen) }
    }
    let body = bodySize(content)
    if case .tour(let model) = content, model.result != nil {
      // Lazy Search's: just under the practice page's words, in the middle, where the box's results were and the eye is
      // (its card was down while the box was up).
      if model.step == .lazySearch { return HintCardLayout.underPageWords(body: body, bounds: bounds, page: page).rounded() }
      // Any other step's stays where it was when the step was done (what it rang changes under
      // it), its top where it was; its circle and line go (`HintSpotlightView`).
      if let placement, case .tour(let shown)? = self.content, shown.step == model.step {
        var kept = placement
        let tip: CGFloat = placement.tip == nil ? 0 : HintCardMetrics.tipLength
        let horizontal = placement.side == .leading || placement.side == .trailing
        kept.card.size = CGSize(width: body.width + (horizontal ? tip : 0), height: body.height + (horizontal ? 0 : tip))
        if kept.card.maxY > bounds.maxY { kept.card.origin.y = max(bounds.minY, bounds.maxY - kept.card.height) }
        return kept.rounded()
      }
    }
    let anchor: (HintAnchorID, CGRect)? = {
      // Mark pages done shows the active row's ✓ (`HintSystem.cardDoneRow`) and points right at it once it's there.
      if case .hint(let model) = content, model.hint == .markDone,
         let doneFrame = Self.anchorFrame(.practiceDoneButton, in: window) {
        return (.practiceDoneButton, doneFrame)
      }
      return content.anchor.flatMap { id in Self.anchorFrame(id, in: window).map { (id, $0) } }
    }()
    guard let (id, frame) = anchor else {
      if content.isFinale {
        var area = page
        // The same past a floating sidebar on the right, over the page's right part.
        if let side = HintAnchors.visibleFrame(.sidebarParts, in: window) {
          if side.midX < area.midX, side.maxX > area.minX, side.maxX + 8 + body.width <= area.maxX {
            area = CGRect(x: side.maxX + 8, y: area.minY, width: area.maxX - side.maxX - 8, height: area.height)
          } else if side.midX >= area.midX, side.minX < area.maxX, area.minX + body.width <= side.minX - 8 {
            area = CGRect(x: area.minX, y: area.minY, width: side.minX - 8 - area.minX, height: area.height)
          }
        }
        return HintCardLayout.centered(body: body, bounds: bounds, page: area).rounded()
      }
      if case .tour(let model) = content, model.step == .askDew, model.needsAI {
        // Beside where its button comes once AI is on: the sidebar's row (its default place), else the top bar's end.
        let inRow = app?.preferences.buttonLayout.place(of: .dewAgent) == .sidebar
        return (inRow ? HintCardLayout.underSidebarRow(body: body, bounds: bounds, page: page)
                      : HintCardLayout.underTopBarEnd(body: body, bounds: bounds, page: page)).rounded()
      }
      return content.isTour ? HintCardLayout.centeredLow(body: body, bounds: bounds, page: page).rounded() : nil
    }
    let inSidebar = frame.maxX <= page.minX + 4
    // Top-bar and bottom-bar buttons take a card under (or over) them, its tip dead on the button; sidebar rows and
    // actions (Tidy and Clear too) a card to their right, past the sidebar's edge, so it never covers the sidebar's rows.
    let verticalAnchor = id == .dewAgentButton || id == .allWorkspacesButton || id == .quickButton
      || id == .focusModeButton || id == .sidebarCreateButton || id == .agentsHubButton || id == .recentWorkspaceButton
    let preferredSide: HintCardLayout.Preference = verticalAnchor ? .vertical : .trailing
    // Every card beside the sidebar stands the same clean gap past its edge.
    let minTrailingX: CGFloat? = inSidebar && !verticalAnchor ? page.minX + m.rowTipGap : nil
    let verticalTipInset: CGFloat = m.tipInset
    switch HintLook.connector(tour: content.isTour) {
    case .pointer:
      var placement = HintCardLayout.beside(body: body, anchor: frame, bounds: bounds, prefers: preferredSide, tip: true,
                                            minTrailingX: minTrailingX, verticalTipInset: verticalTipInset)
      if HintLook.targetCue == .tint, !content.isTour {
        placement.target = frame
        placement.targetRadius = Self.cornerRadius(of: id, frame: frame)
        // As much as a selected row has; a page row already carries its selection's tint: a light extra touch, never a
        // double slab.
        placement.plate = id == .activePageRow || id == .folderTarget ? 0.08 : 0.25
      }
      return placement.rounded()
    case .ring:
      guard content.isTour else {
        var placement = HintCardLayout.beside(body: body, anchor: frame.insetBy(dx: -m.ringOutset, dy: -m.ringOutset), bounds: bounds,
                                              prefers: preferredSide, tip: false, minTrailingX: minTrailingX,
                                              verticalTipInset: verticalTipInset)
        placement.target = frame.insetBy(dx: -m.ringOutset, dy: -m.ringOutset)
        placement.targetRadius = Self.cornerRadius(of: id, frame: frame) + m.ringOutset
        return placement.rounded()
      }
      fallthrough
    case .line:
      return HintCardLayout.apart(body: body, anchor: frame, radius: Self.cornerRadius(of: id, frame: frame), bounds: bounds, page: page,
                                  prefers: id == .dewAgentButton || id == .sidebarToggle || (id == .homeWorkspaceTile && Self.rowIsOn(in: window)) ? .vertical : .trailing,
                                  line: HintLook.connector(tour: content.isTour) == .line,
                                  enter: content.isTour ? m.tourTitleLine : m.titleLine,
                                  meet: id == .workspaceRow ? Self.clearHeight(beside: frame, in: window)
                                    : id == .homeWorkspaceTile ? Self.clearHeight(beside: frame, in: window, nearest: true)
                                    : id == .sidebarParts ? frame.minY + min(frame.height / 2, 170) : nil,
                                  gap: id == .workspaceRow || id == .homeWorkspaceTile ? 24 : m.apart,
                                  bendOut: id == .homeWorkspaceTile ? 5 : m.lineBend,
                                  extra: content.isTour && HintLook.line == .marker ? HintMarker.room : 0,
                                  drop: content.isTour && HintLook.line == .marker ? HintMarker.drop : 0,
                                  keepsToPage: !(id == .homeWorkspaceTile && Self.rowIsOn(in: window))).rounded()
    }
  }

  /// A height at which a line from the workspaces to the page crosses nothing in the sidebar between them: the clear
  /// bands are known from the broom's place, with the sidebar's own gaps (`Sidebar`'s).
  private static func clearHeight(beside rail: CGRect, in window: NSWindow, nearest: Bool = false) -> CGFloat? {
    guard let broom = HintAnchors.visibleFrame(.tidyBroom, in: window), let height = window.contentView?.bounds.height else { return nil }
    let actions = CGRect(x: broom.minX, y: height - broom.maxY, width: broom.width, height: broom.height)
    let titleTop = actions.minY - Sidebar.titleToActions - RowSize.title
    let bands = [titleTop - Sidebar.favoritesToTitle / 2 + 5.5, actions.maxY + Sidebar.actionsToFirstPage / 2]
    if nearest { return bands.min { abs($0 - rail.midY) < abs($1 - rail.midY) } }
    return bands.first { $0 >= rail.minY + 16 && $0 <= rail.maxY - 16 }
  }

  /// The workspaces are a row that opens from the workspace's name in this window.
  private static func rowIsOn(in window: NSWindow) -> Bool {
    (NSApp.delegate as? AppDelegate)?.services?.windows.open.first { $0.window === window }?.workspaceRow.isOn == true
  }

  /// The control's frame from the window's top left, when enough of it is in sight to point at.
  private static func anchorFrame(_ id: HintAnchorID, in window: NSWindow) -> CGRect? {
    guard let visible = HintAnchors.visibleFrame(id, in: window), let height = window.contentView?.bounds.height else { return nil }
    let workspaceRow = rowIsOn(in: window)
    let usual: CGFloat = switch id {
    case .activePageRow, .playgroundPageRow, .folderTarget, .agentsNewChatButton, .newPageButton: RowSize.pill
    case .workspaceRow: workspaceRow ? WorkspaceGridPlan.slotHeight : Metrics.workspaceTilePitch
    case .homeWorkspaceTile: workspaceRow ? WorkspaceRowSlots.cell : Metrics.workspaceTileSize
    case .practiceDoneButton: RowSize.iconSlot
    case .dewAgentButton, .focusModeButton, .sidebarToggle: Metrics.topBarButtonHeight
    case .dewAgentSetupPrompt: 27
    // (Dew Agent's New chat, in its panel's header.)
    case .dewAgentNewChat: 20
    // (The plan's Open and Apply in the chat, side by side: `PromptCard.ActionButton.height`.)
    case .dewAgentSetupPlan: PromptCard.ActionButton.height
    // (`WorkspaceActionsRow.height`.)
    case .tidyBroom, .clearButton: TabListRowMetrics.actionsHeight
    // (In the sidebar's bottom bar a corner button; in the workspace column, a tile.)
    case .allWorkspacesButton, .quickButton, .sidebarCreateButton, .agentsHubButton, .recentWorkspaceButton: 24
    case .nowPlayingCard: 34
    case .sidebarParts: 120
    case .sidebarPinned: 30
    case .sidebarPages, .sidebarSide: 40
    }
    guard visible.height >= usual * 0.6, visible.width >= 16 else { return nil }
    var frame = CGRect(x: visible.minX, y: height - visible.maxY, width: visible.width, height: visible.height)
    if id == .practiceDoneButton {
      let side = min(frame.width, frame.height)
      frame = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
    }
    return frame
  }

  /// The control's own corner radius: its ring is concentric with it.
  /// Ask Dew's: its raised key's in the sidebar's row (the key is what's tagged, `dewAgentKeyHeight` tall), its glyph's 5
  /// among the top bar's buttons.
  private static func cornerRadius(of id: HintAnchorID, frame: CGRect) -> CGFloat {
    switch id {
    case .dewAgentButton: frame.height < Metrics.topBarButtonHeight - 1 ? Metrics.dewAgentKeyCornerRadius : Metrics.topBarButtonCornerRadius
    case .focusModeButton, .sidebarToggle: Metrics.topBarButtonCornerRadius
    case .tidyBroom, .clearButton: 7
    case .activePageRow, .playgroundPageRow, .folderTarget, .agentsNewChatButton, .workspaceRow, .homeWorkspaceTile:
      Metrics.tabRowCornerRadius
    case .sidebarParts, .nowPlayingCard: 12
    case .sidebarPinned, .sidebarPages, .sidebarSide, .newPageButton: 10
    case .practiceDoneButton: Metrics.tabActionCornerRadius
    case .allWorkspacesButton, .quickButton, .sidebarCreateButton, .agentsHubButton, .recentWorkspaceButton: 10
    case .dewAgentSetupPrompt: 13.5
    case .dewAgentNewChat: 8
    case .dewAgentSetupPlan: 10
    }
  }

  /// The card's size without a tip. Kept for the card it was measured for: the ticker asks 30 times a second.
  private func bodySize(_ content: Content) -> CGSize {
    if let measured, measured.content == content { return measured.size }
    guard let app else { return .zero }
    let size = HintCardView.measure(content, palette: app.palette)
    measured = (content, size)
    return size
  }

  /// The card as it shows now, made again when what it draws or where its tip is changed.
  private func card(for content: Content, placement: HintPlacement) -> HintCardView? {
    guard let app else { return nil }
    if let shown = hosting?.card, shown.content.drawsSame(as: content), shown.side == placement.side, shown.tip == placement.tip {
      return shown
    }
    let actions = HintCardActions(
      gotIt: { [weak self] in self?.end(.gotIt) }, later: { [weak self] in self?.end(.later) },
      skip: { [weak self] in self?.app?.hints?.tourSkip() }, showMe: { [weak self] in self?.app?.hints?.tourShowMe() },
      finish: { [weak self] in self?.app?.hints?.tourFinish() },
      openOffer: { [weak self] in self?.app?.hints?.tourOpenOffer() },
      goAhead: { [weak self] in self?.app?.hints?.tourDewAgentSetupGoAhead() },
      notNow: { [weak self] in self?.app?.hints?.tourDewAgentSetupNotNow() },
      next: { [weak self] in self?.app?.hints?.tourNext() },
      setupLater: { [weak self] in self?.app?.hints?.tourSetupLater() },
      setupNext: { [weak self] in self?.app?.hints?.tourSetupNext() },
      setupShowPlan: { [weak self] in self?.app?.hints?.tourSetupShowPlan() },
      openSidebar: { [weak self] in self?.app?.hints?.tourOpenSidebar() },
      turnOffTips: { [weak self] in if let app = self?.app { app.hints?.turnOffTips(in: app) } })
    let card = HintCardView(content: content, side: placement.side, tip: placement.tip, palette: app.palette, actions: actions)
    card.setStage(stage, animated: false)
    // (On its way to the next step, or waiting to go: its buttons faded, as the card before had them.)
    card.setMoving(holding || gliding, animated: false)
    return card
  }

  /// The clear room the placed card's panel has round it.
  private var room: HintRoom {
    if let keptRoom { return keptRoom }
    guard let placement else { return HintRoom() }
    return .around(placement.card.size, home: placement.home, rises: HintLook.entrance == .rise,
                   extra: HintChecks.enabled ? Self.extraRoom : 0)
  }

  private func showPanel(on window: NSWindow, app: AppState) {
    let panel = self.panel ?? HintPanel()
    if hosting == nil {
      let hosting = HintHostingView(frame: .zero)
      hosting.onHover = { [weak self] inside in self?.hoverChanged(inside) }
      panel.contentView = hosting
      self.hosting = hosting
    }
    self.panel = panel
    panel.appearance = NSAppearance(named: app.palette.resolvedColorScheme == .dark ? .darkAqua : .aqua)
    applyFrame(in: window)
    panel.level = window.level
    panel.alphaValue = 1
    panel.takesPointer()
    if panel.parent !== window {
      panel.parent?.removeChildWindow(panel)
      window.addChildPanel(panel, ordered: .above)
    }
    panel.displayIfNeeded()
    observe(window)
    spotlight?.sync(animated: false)
  }

  /// The panel over the card's place: the card and its clear room, in screen coordinates; clicks and hover count inside
  /// the card's outline only. Not while the card glides: the glide moves the panel, and puts it right when it lands.
  private func applyFrame(in window: NSWindow, fadesWords: Bool = false) {
    guard let panel, let placement, !gliding else { return }
    let frame = panelFrame(card: placement.card, in: window)
    if panel.frame != frame { panel.setFrame(frame, display: true) }
    layoutCard(fadesWords: fadesWords)
    if !isLeaving {
      let room = self.room
      hosting?.hitPath = HintCardShape(side: placement.side, tip: placement.tip)
        .path(in: CGRect(x: room.left, y: room.top, width: placement.card.width, height: placement.card.height))
    }
    if HintChecks.enabled { Self.shownRoom = room }
  }

  /// The card as it shows now in its panel, at its place past the clear room. `fadesWords`: a tour card's words changed
  /// in place or on the way (its result, the next step): the words before fade out in the new card as its own come in
  /// (`TourCardView`'s `wordsSerial`).
  private func layoutCard(fadesWords: Bool) {
    guard let content, let placement, let view = self.card(for: content, placement: placement) else { return }
    let before = hosting?.card
    hosting?.show(view)
    if fadesWords, let before, before !== view {
      // (The words crossfade with animations off too.)
      view.takeWords(from: before)
    }
    let room = self.room
    let place = CGRect(x: room.left, y: room.top, width: placement.card.width, height: placement.card.height)
    if view.frame != place {
      view.frame = place
      // (Its scale about its tip's point follows its frame.)
      view.home = placement.home
      view.setStage(stage, animated: false)
    }
    view.home = placement.home
  }

  /// The panel's frame on screen for a card at `card` (window coordinates from the top left): the card and its clear
  /// room.
  private func panelFrame(card: CGRect, in window: NSWindow) -> NSRect {
    let height = window.contentView?.bounds.height ?? 0
    let room = self.room
    let inWindow = NSRect(x: card.minX - room.left, y: height - card.maxY - room.bottom, width: card.width + room.left + room.right,
                          height: card.height + room.top + room.bottom)
    return window.convertToScreen(inWindow)
  }

  /// The card's text or its control's place changed: it's measured and placed again (`redraw`: what it shows changed;
  /// `fadesWords`: a tour step's result came in place of its words). Not while the card holds for the next step or glides
  /// there.
  private func replace(redraw: Bool = false, fadesWords: Bool = false) {
    guard let app, let window = app.window, let content, !isLeaving, !gliding, !holding else { return }
    // A tour card's control gone for a moment (the ✓ it rings moves with the page in front): the card stays where it
    // is. The tour hides it if the control stays away. (A step's result card keeps its place by itself, at its own size:
    // `place`.)
    let isResult: Bool = if case .tour(let model) = content { model.result != nil } else { false }
    if content.isTour, !isResult, let anchor = content.anchor, placement?.target != nil, Self.anchorFrame(anchor, in: window) == nil {
      if redraw { applyFrame(in: window, fadesWords: fadesWords); spotlight?.sync(animated: true) }
      return
    }
    guard let next = place(content, in: window) else {
      if case .hint(let model) = content { end(.withdrawn, model) }
      return
    }
    guard next != placement || redraw else { return }
    placement = next
    applyFrame(in: window, fadesWords: fadesWords)
    spotlight?.sync(animated: true)
  }

  // MARK: While it's up

  /// How often the card's control is looked at.
  private enum TickRate {
    case fast
    case slow

    var interval: TimeInterval { self == .fast ? 1.0 / 30 : 1.0 / 3 }
  }

  /// Looks at the control's place while a card is up: 30 times a second while the place changes, three times a second
  /// once it has been still for a second; not at all for a card with no control, while Dew isn't in front, nor while its
  /// window is in the Dock.
  private func startTicker(_ rate: TickRate) {
    // (A card holding for the next step looks too, whatever it points at: it's waiting for the next control.)
    guard content?.anchor != nil || holding, looksNow else { return stopTicker() }
    if let ticker, ticker.timeInterval == rate.interval { return }
    ticker?.invalidate()
    let timer = Timer(timeInterval: rate.interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    if rate == .slow { timer.tolerance = 0.1 }
    RunLoop.main.add(timer, forMode: .common)
    ticker = timer
  }

  private func stopTicker() {
    ticker?.invalidate()
    ticker = nil
  }

  /// Dew is the app in front (a test run is never in front: there the cards show all the same, `ignoresInactive`).
  private var looksNow: Bool { NSApp.isActive || app?.hints?.ignoresInactive == true }

  private func tick() {
    guard let app, let window = app.window, panel != nil, content != nil else { return }
    guard looksNow else { return stopTicker() }
    // In the Dock: nothing to follow until it's back (`didDeminiaturize` looks again).
    guard !window.isMiniaturized else { return stopTicker() }
    guard window.isVisible else { return startTicker(.slow) }
    guard !inFullScreenTransition, !gliding else { return }
    // Between two steps (is the next step's control in its place yet?), or the card was taken down meanwhile:
    if holding || wanted == nil {
      if !holding { note("tick: nothing wanted") }
      return reconcile()
    }
    refreshChrome()
    let before = placement
    replace()
    let now = ProcessInfo.processInfo.systemUptime
    if placement != before || window.inLiveResize {
      lastMoved = now
      startTicker(.fast)
    } else if now - lastMoved > 1 {
      startTicker(.slow)
    }
  }

  /// The panel follows its window's light or dark, and its level (full screen changes it).
  private func refreshChrome() {
    guard let app, let window = app.window, let panel, content != nil else { return }
    let scheme = app.palette.resolvedColorScheme == .dark ? NSAppearance.Name.darkAqua : .aqua
    if panel.appearance?.name != scheme { panel.appearance = NSAppearance(named: scheme) }
    if panel.level != window.level { panel.level = window.level }
  }

  /// The palette changed (the theme, the accent): the card and its drawing in the window follow it.
  func restyle() {
    hosting?.card?.restyle()
    spotlight?.sync(animated: false)
  }

  private func observe(_ window: NSWindow) {
    guard observers.isEmpty else { return }
    let center = NotificationCenter.default
    func on(_ name: Notification.Name, _ body: @escaping @MainActor (HintPresenter) -> Void) {
      observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { if let self { body(self) } }
      })
    }
    on(NSWindow.willEnterFullScreenNotification) { $0.fullScreenTransition(true) }
    on(NSWindow.willExitFullScreenNotification) { $0.fullScreenTransition(true) }
    on(NSWindow.didEnterFullScreenNotification) { $0.fullScreenTransition(false) }
    on(NSWindow.didExitFullScreenNotification) { $0.fullScreenTransition(false) }
    on(NSWindow.willCloseNotification) { $0.close() }
    on(NSWindow.willStartLiveResizeNotification) { $0.startTicker(.fast) }
    on(NSWindow.didDeminiaturizeNotification) { presenter in
      presenter.lastMoved = ProcessInfo.processInfo.systemUptime
      presenter.startTicker(.fast)
    }
    observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.content != nil else { return }
        self.lastMoved = ProcessInfo.processInfo.systemUptime
        self.startTicker(.fast)
      }
    })
  }

  private func fullScreenTransition(_ running: Bool) {
    inFullScreenTransition = running
    panel?.alphaValue = running ? 0 : 1
    if !running { replace() }
  }

  /// The pointer came onto the card or left it.
  private func hoverChanged(_ inside: Bool) {
    guard hovering != inside else { return }
    hovering = inside
  }

  // MARK: Leaving

  /// "Got it!" or "Later" on the shown hint.
  private func end(_ ending: HintEnding) {
    guard case .hint(let model) = content, stage == .shown else { return }
    end(ending, model)
  }

  /// The hint ended here: the system hears how, and how long the card was up.
  private func end(_ ending: HintEnding, _ model: HintCardModel) {
    guard !ended.contains(model.token) else { return }
    ended.insert(model.token)
    let visibleFor = shownAt.map { Date().timeIntervalSince($0) } ?? 0
    app?.hints?.cardEnded(token: model.token, ending, visibleFor: visibleFor)
    leave()
  }

  /// Fades the card out, then takes it down.
  private func leave() {
    guard content != nil, !isLeaving else { return }
    note("leave")
    let animates = app?.preferences.enableAnimations ?? true
    // The tour finished with its last card: the light crosses the window as the card goes.
    if content?.isFinale == true, app?.hints?.isTourRunning == false, animates, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      finaleSweep += 1
      spotlight?.sweep()
    }
    guard animates, stage == .shown else { return takeDown() }
    // A card on its way out answers nothing: every press on it is handed on to the window.
    hosting?.hitPath = nil
    setStage(.leaving, animated: true)
    exit = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(190))
      guard !Task.isCancelled else { return }
      self?.takeDown()
    }
  }

  /// The person just did what the hint teaches: a ✓ for a moment, then the card shrinks toward its control.
  private func goHome(_ model: HintCardModel) {
    guard !isLeaving else { return }
    ended.insert(model.token)
    let animates = app?.preferences.enableAnimations ?? true
    guard animates, stage == .shown else { return takeDown() }
    hosting?.hitPath = nil
    setStage(.mastered, animated: true)
    exit = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(700))
      guard !Task.isCancelled, let self else { return }
      self.setStage(.home, animated: true)
      try? await Task.sleep(for: .milliseconds(330))
      guard !Task.isCancelled else { return }
      self.takeDown()
    }
  }

  /// The card is gone: its panel leaves the window, and whatever the system wants next shows.
  private func takeDown(looksAgain: Bool = true) {
    note("take down")
    entrances += 1
    exit = nil
    endHold()
    gliding = false
    keptRoom = nil
    if content?.isTour == true { tourGoneAt = ProcessInfo.processInfo.systemUptime }
    stopTicker()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
    inFullScreenTransition = false
    hosting?.endHover()
    hovering = false
    content = nil
    placement = nil
    stage = .hidden
    shownAt = nil
    hosting?.show(nil)
    if let panel {
      panel.parent?.removeChildWindow(panel)
      panel.orderOut(nil)
    }
    spotlight?.sync(animated: false)
    if looksAgain { reconcile() }
  }
}

/// A main window's Tips layer (`HintOverlay`): the owner of the window's presenter, told when the system's cards, the
/// page's frame or the window's light or dark change; and the in-window drawing (`HintSpotlightView`).
@MainActor
final class HintOverlayView: NSView {
  private let app: AppState
  let presenter = HintPresenter()
  private let spotlight = HintSpotlightView()
  private var page: CGRect = .zero
  private var observation: StateObservation?
  private var on = false
  private var allowed = false
  private var spotlightActive = false
  /// The palette's colors and glass/incognito state the card was last drawn in.
  private struct StyleState: Equatable {
    var background: NSColor
    var accent: NSColor
    var glassFrame: Bool
    var incognito: Bool
  }
  private var styleState: StyleState?
  /// Its window closed: the layer is gone with it.
  private var windowClosed = false
  private var closeWatch: NSObjectProtocol?

  private struct Inputs: Equatable {
    var card: HintCardModel?
    var tour: TourCardModel?
    var dark: Bool
    /// The colors and glass flags a card is drawn in, from the palette.
    var background: NSColor?
    var accent: NSColor?
    var glassFrame: Bool = false
    var incognito: Bool = false
  }

  override var isFlipped: Bool { true }

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    addSubview(spotlight)
    spotlight.presenter = presenter
    presenter.spotlight = spotlight
    spotlight.app = app
    spotlight.onActiveChanged = { [weak self] active in
      guard let self else { return }
      self.spotlightActive = active
      self.isHidden = !(self.allowed && active)
    }
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The window closing takes the layer with it: its presenter closes (a card up there is withdrawn) and stops
  /// following the system, so a closed window held on to never shows a card the system meant for another one.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let closeWatch { NotificationCenter.default.removeObserver(closeWatch) }
    closeWatch = nil
    guard let window else { return }
    closeWatch = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.windowClosed = true
        self.on = false
        self.observation = nil
        self.presenter.close()
      }
    }
  }

  /// Laid over the window (`bounds`), the main page's card being `page`. `shown` false (the sign-in or setup card is
  /// up): the presenter closes.
  func place(frame: CGRect, page: CGRect, shown: Bool) {
    if self.frame != frame { self.frame = frame }
    spotlight.frame = bounds
    allowed = shown
    isHidden = !(shown && spotlightActive)
    guard shown, !windowClosed else {
      if on {
        on = false
        observation = nil
        presenter.close()
      }
      return
    }
    let moved = page != self.page
    self.page = page
    if !on {
      on = true
      observation = StateObservation(value: { [weak self] () -> Inputs in
        guard let self else { return Inputs(dark: false) }
        let palette = self.app.palette
        return Inputs(card: self.app.hints?.card, tour: self.app.hints?.tourCard, dark: palette.resolvedColorScheme == .dark,
                      background: palette.background, accent: palette.accent, glassFrame: palette.glassFrame,
                      incognito: palette.incognito)
      }, changed: { [weak self] _ in
        guard let self else { return }
        let palette = self.app.palette
        let style = StyleState(background: palette.background, accent: palette.accent,
                               glassFrame: palette.glassFrame, incognito: palette.incognito)
        if style != self.styleState {
          self.styleState = style
          self.presenter.restyle()
        }
        self.presenter.update(app: self.app, page: self.page)
        self.spotlight.sync(animated: true)
      })
      styleState = StyleState(background: app.palette.background, accent: app.palette.accent,
                              glassFrame: app.palette.glassFrame, incognito: app.palette.incognito)
      presenter.update(app: app, page: page)
    } else if moved {
      presenter.update(app: app, page: page)
    }
  }
}
