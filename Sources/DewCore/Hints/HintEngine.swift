import Foundation

/// The numbers Tips are paced by. A hint is set off by what the person just did and shows right then: the clock only
/// keeps two cards apart and brings the few crucial hints up for someone whose moment never came
/// (`HintDefinition.byUse`).
public struct HintPacing: Sendable, Equatable {
  /// Time between two things the person did that still counts as using Dew.
  public var idleLimit: TimeInterval = 5 * 60
  /// Away this long: the next thing they do starts a new session.
  public var sessionGap: TimeInterval = 30 * 60
  /// No hint this soon after Dew opens.
  public var quietAfterLaunch: TimeInterval = 60
  /// Use (active time) between the tour's end and the first hint.
  public var quietAfterTour: TimeInterval = 5 * 60
  /// Use (active time) between two hints, counted from when the last one left the screen, by back-off step (it steps
  /// up while hints are left alone).
  public var gaps: [TimeInterval] = [10, 20, 40, 60, 120].map { $0 * 60 }
  public var perDay = 4
  public var perDayReduced = 2
  /// A hint waits this long after what set it off, so it doesn't land on top of it.
  public var settle: TimeInterval = 1.5
  /// While the moment isn't quiet, look again this often…
  public var retry: TimeInterval = 5
  /// …until the chance is this old: then it's gone until it's set off again.
  public var chanceLifetime: TimeInterval = 120
  /// "Later": not before this long, the first and the second time. A third "Later" retires the hint.
  public var laterDelays: [TimeInterval] = [1, 3].map { $0 * 86_400 }
  /// Hints never time out: a tip doesn't dismiss itself. One hidden by its moment passing
  /// after it was seen is never retired by that: it may come back at its next moment, not before this long.
  public var hiddenDelay: TimeInterval = 2 * 3600
  /// Hints in a row left alone (hidden after they were seen, or "Got it!" too soon to read) before the gap steps up.
  public var unreadStreakToBackOff = 3
  /// "Got it!" sooner than this wasn't read.
  public var readTime: TimeInterval = 1.5
  /// A hint taken down sooner than this never counted as shown, and may come back after `withdrawnDelay`.
  public var seenTime: TimeInterval = 3
  public var withdrawnDelay: TimeInterval = 30 * 60
  /// Doing what a hint taught within this long of seeing it: the hint worked (the gap goes back to normal).
  public var creditWindow: TimeInterval = 7 * 86_400
  /// A chance to use a key, this many times in `shortcutWindow`, before "Next time, use the shortcut!".
  public var shortcutChances = 3
  public var shortcutWindow: TimeInterval = 7 * 86_400
  /// A command run by its key this often needs no hint about its key.
  public var shortcutKeyUses = 2
  /// Per-command records kept (`HintLedger.shortcuts`): the ones touched longest ago go first.
  public var shortcutRecords = 120
  /// Back and forth between two pages this many times in `flipWindow`.
  public var flips = 4
  public var flipWindow: TimeInterval = 120
  /// The crucial hints show after enough use even when their moment never came (`HintDefinition.byUse`).
  public var safetyNets = true

  public init() {}
}

/// Tips' brain: what the person does comes in (`handle`), what to show comes out. A value: the app keeps one per
/// profile, gives it the time, and does what its effects say. It never looks at a clock, a file or a view.
public struct HintEngine: Sendable {
  public private(set) var ledger: HintLedger
  public let catalog: [HintDefinition]
  public var pacing: HintPacing
  private let calendar: Calendar

  // Not kept between launches:
  private struct Chance: Sendable {
    var openedAt: Date
    var command: CommandID?
    var fromNet: Bool = false
    var bypassesQuiet: Bool = false
  }
  private struct Pending: Sendable { var token: Int; var hint: HintID; var command: CommandID?; var dueAt: Date }
  private struct Showing: Sendable {
    var token: Int; var hint: HintID; var command: CommandID?
    var presentedAt: Date?
    /// The pacing as it was before this card showed (put back when it turns out nobody saw it).
    var impressionsBefore: [Date]; var lastImpressionActiveBefore: Double?
    /// Whether presenting `tourSkipped` incremented `ask-dew`'s `shows` from 0 to 1 (reverted on early unseen withdrawal).
    var bumpedAskDewShows: Bool = false
  }
  private var chances: [HintID: Chance] = [:]
  private var netCooldowns: [HintID: Date] = [:]
  private var pending: Pending?
  private var showing: Showing?
  private var recentPages: [(page: Int, at: Date)] = []
  private var nextToken = 1
  /// Single-event deferrals retained across an active tour or `quietAfterTour` so early confusion or a link's arrival in
  /// Junk drawer isn't lost to the 120s chance expiry.
  private var pendingLookedLost = false
  private var pendingLinkArrival = false

  public init(catalog: [HintDefinition] = HintCatalog.all, ledger: HintLedger = HintLedger(), pacing: HintPacing = HintPacing(),
              calendar: Calendar = .current) {
    self.catalog = catalog; self.ledger = ledger; self.pacing = pacing; self.calendar = calendar
  }

  /// The hint on screen (or about to be), if any.
  public var visibleHint: HintID? { showing?.hint }
  /// Its token, and whether the app has said it's on screen.
  public var visible: (token: Int, hint: HintID, command: CommandID?, presented: Bool)? {
    showing.map { ($0.token, $0.hint, $0.command, $0.presentedAt != nil) }
  }
  /// The hint waiting for things to settle before it shows.
  public var waitingHint: HintID? { pending?.hint }
  /// Hints with a chance open right now (for `dew hints state` and tests).
  public var openChances: [HintID] { chances.keys.sorted { $0.rawValue < $1.rawValue } }

  /// Whether a hint is already retired in the ledger (mastered, gotIt, unread, or later-exhausted).
  public func isRetired(_ hint: HintID) -> Bool {
    ledger.records[hint.rawValue]?.retired != nil
  }

  /// Directly retires a contextual tip rendered outside the normal chance queue (e.g. beside Lazy Search or inside a
  /// Mini Window), recording the retirement in the same persisted ledger so Reset tips restores it cleanly.
  public mutating func retireDirect(_ hint: HintID, why: HintRetirement, now: Date) -> [HintEffect] {
    var record = ledger.records[hint.rawValue] ?? HintRecord()
    guard record.retired == nil else { return [] }
    if record.shows == 0 {
      record.shows = 1
      record.lastShown = now
    }
    retire(&record, why, hint: hint, now: now)
    ledger.records[hint.rawValue] = record
    chances[hint] = nil
    var effects: [HintEffect] = [.save]
    if let card = showing, card.hint == hint {
      showing = nil
      if card.presentedAt != nil { ledger.lastImpressionActive = ledger.activeSeconds }
      effects.insert(.withdraw(token: card.token, mastered: why == .mastered), at: 0)
    }
    if pending?.hint == hint { pending = nil }
    return effects
  }

  // MARK: - Events in

  public mutating func handle(_ event: HintEvent, context: HintContext, now: Date) -> [HintEffect] {
    var effects: [HintEffect] = []
    let before = ledger.withoutClock
    tick(event, context: context, now: now, effects: &effects)

    switch event {
    case .launched, .activity, .contextChanged, .wake:
      break
    case .signal(let signal):
      record(signal, context: context, now: now, effects: &effects)
    case .pageSwitched(let page, let via):
      pageSwitched(page, via: via, context: context, now: now, effects: &effects)
    case .command(let id, let via):
      command(id, via: via, context: context, now: now, effects: &effects)
    case .shortcutChance(let id, let classic):
      shortcutChance(id, classic: classic, now: now)
    case .presented(let token):
      presented(token, now: now)
    case .notPresented(let token):
      if showing?.token == token, let hint = showing?.hint {
        showing = nil
        if chances[hint]?.fromNet == true { netCooldowns[hint] = now.addingTimeInterval(60) }
        chances[hint] = nil
      }
    case .ended(let token, let ending, let visibleFor):
      ended(token, ending, visibleFor: visibleFor, now: now)
    case .setupFinished(let cohort, let tour):
      ledger.setupFinished = true
      if tour {
        startTour(cohort: cohort, now: now, effects: &effects)
      } else if ledger.tourEndedActive == nil {
        ledger.tourEndedActive = ledger.activeSeconds
      }
    case .tourRestart(let cohort):
      ledger.setupFinished = true
      startTour(cohort: cohort, now: now, effects: &effects)
    case .tourStepDone(let step, let performed):
      guard ledger.tour.isActive, ledger.tour.step == step, let next = step.next else { break }
      if performed, !ledger.tour.practiced.contains(step) {
        ledger.tour.practiced.append(step)
      }
      ledger.tour.step = next
      ledger.tour.launchesWithoutProgress = 0
      effects.append(.tour(.show(next, cohort: ledger.tour.cohort ?? .fresh, resumed: false)))
    case .tourSkip:
      if ledger.tour.isActive { endTour(completed: false, queueReceipt: true, now: now, effects: &effects) }
    case .tourSkipTo(let step):
      guard ledger.tour.isActive, let at = ledger.tour.step, let from = TourStep.allCases.firstIndex(of: at),
            let to = TourStep.allCases.firstIndex(of: step), to > from else { break }
      ledger.tour.step = step
      effects.append(.tour(.show(step, cohort: ledger.tour.cohort ?? .fresh, resumed: false)))
    case .tourFinish:
      if ledger.tour.isActive { endTour(completed: true, queueReceipt: false, now: now, effects: &effects) }
    case .reset:
      reset(now: now, effects: &effects)
    case .outsideTeaching:
      ledger.impressions.append(now)
      ledger.impressions.removeAll { now.timeIntervalSince($0) > 7 * 86_400 }
      ledger.lastImpressionActive = ledger.activeSeconds
    }

    for (id, chance) in chances where now.timeIntervalSince(chance.openedAt) > pacing.chanceLifetime {
      chances[id] = nil
      if chance.fromNet { netCooldowns[id] = now.addingTimeInterval(300) }
    }
    flushDeferredChances(context: context, now: now, effects: &effects)
    openSafetyNets(context: context, now: now, effects: &effects)
    arbitrate(context: context, now: now, effects: &effects)
    if ledger.withoutClock != before { effects.append(.save) }
    return effects
  }

  // MARK: - Time

  /// Events that are the person doing something (the rest are the app talking to the engine).
  private static func isActivity(_ event: HintEvent) -> Bool {
    switch event {
    case .launched, .activity, .signal, .pageSwitched, .command, .shortcutChance, .tourStepDone,
         .tourSkip, .tourSkipTo, .tourFinish, .tourRestart, .setupFinished:
      return true
    case .ended(_, let ending, _):
      return ending == .gotIt || ending == .later
    case .contextChanged, .wake, .presented, .notPresented, .reset, .outsideTeaching:
      return false
    }
  }

  private mutating func tick(_ event: HintEvent, context: HintContext, now: Date, effects: inout [HintEffect]) {
    guard Self.isActivity(event) else { return }
    var ordinaryLaunch: Bool?
    if case .launched(let ordinary) = event { ordinaryLaunch = ordinary }
    var newSession = ordinaryLaunch != nil || ledger.lastEventAt == nil || ledger.sessionStartedAt == nil
    if let last = ledger.lastEventAt {
      let delta = now.timeIntervalSince(last)
      if delta >= pacing.sessionGap { newSession = true }
      // A clock set back gives a negative gap: no time counted, and nothing else is hurt (pacing runs on active time).
      else if delta > 0, delta <= pacing.idleLimit, !newSession {
        ledger.activeSeconds += delta
      }
    }
    ledger.lastEventAt = now
    if newSession {
      ledger.sessions += 1
      ledger.sessionStartedAt = now
      ledger.sessionCounts = [:]
      recentPages = []
    }
    let day = dayKey(now)
    if day != ledger.lastActiveDay {
      ledger.lastActiveDay = day
      ledger.activeDays += 1
    }
    // With Tips off the tour is silent (the app shows none of it): a launch then is no chance it was given, and it keeps
    // its step for when Tips come back on.
    if let ordinaryLaunch { launched(ordinary: ordinaryLaunch && context.tipsOn, now: now, effects: &effects) }
  }

  private func dayKey(_ date: Date) -> String {
    let c = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  // MARK: - The tour

  /// Dew opened with the tour unfinished: it comes back where it was, once. A second launch of the person's own without
  /// a step done ends it silently (the updater's restart or a launch after a crash never counts against it).
  private mutating func launched(ordinary: Bool, now: Date, effects: inout [HintEffect]) {
    guard ledger.tour.isActive, let step = ledger.tour.step else { return }
    if ordinary { ledger.tour.launchesWithoutProgress += 1 }
    if ledger.tour.launchesWithoutProgress >= 2 {
      endTour(completed: false, queueReceipt: false, now: now, effects: &effects)
    } else {
      effects.append(.tour(.show(step, cohort: ledger.tour.cohort ?? .fresh, resumed: true)))
    }
  }

  private mutating func startTour(cohort: TourCohort, now: Date, effects: inout [HintEffect]) {
    takeDown(mastered: false, blameless: true, now: now, effects: &effects)
    pending = nil
    chances = [:]
    // Allow the skip receipt once for this tour run if the person explicitly skips again after Restart walkthrough.
    ledger.records[HintID.tourSkipped.rawValue] = nil
    ledger.tour.status = .active
    ledger.tour.step = .first
    ledger.tour.cohort = cohort
    ledger.tour.launchesWithoutProgress = 0
    ledger.stats.toursStarted += 1
    effects.append(.tour(.show(.first, cohort: cohort, resumed: false)))
  }

  private mutating func endTour(completed: Bool, queueReceipt: Bool, now: Date, effects: inout [HintEffect]) {
    if completed {
      ledger.stats.toursCompleted += 1
    } else if let step = ledger.tour.step {
      ledger.stats.toursSkippedAt[step.rawValue, default: 0] += 1
    }
    ledger.tour.status = completed ? .completed : .skipped
    ledger.tour.step = nil
    ledger.tour.launchesWithoutProgress = 0
    ledger.tourEndedActive = ledger.activeSeconds
    if queueReceipt, let def = HintCatalog.definition(.tourSkipped, in: catalog),
       ledger.records[HintID.tourSkipped.rawValue]?.retired == nil {
      chances[.tourSkipped] = Chance(openedAt: now, command: def.command, fromNet: false, bypassesQuiet: true)
    }
    effects.append(.tour(.end(completed: completed)))
  }

  // MARK: - Counting

  private mutating func command(_ id: CommandID, via: HintVia, context: HintContext, now: Date, effects: inout [HintEffect]) {
    // The tour's own practice teaches nothing about what the person already knew.
    guard !ledger.tour.isActive else { return }
    commandRan(id, context: context, now: now, effects: &effects)
    guard via == .key || via == .classicKey else { return }
    if !ledger.keyCommands.contains(id.rawValue), ledger.keyCommands.count < 40 { ledger.keyCommands.append(id.rawValue) }
    // A classic key isn't the Dew way: it never retires the hint that teaches Dew's own key.
    for hint in via == .key ? [HintID.shortcut, .dewWay] : [.shortcut] {
      let key = Self.shortcutKey(hint, id)
      // Counted from the first key use, chance or no chance yet: someone who already uses the key is never told to.
      var record = ledger.shortcuts[key] ?? HintRecord()
      guard record.retired == nil else { continue }
      record.keyUses += 1
      if record.keyUses >= pacing.shortcutKeyUses {
        retire(&record, .mastered, hint: hint, now: now)
        if showing?.hint == hint, showing?.command == id { takeDown(mastered: true, now: now, effects: &effects) }
        if chances[hint]?.command == id { chances[hint] = nil }
        if pending?.hint == hint, pending?.command == id { pending = nil }
      }
      ledger.shortcuts[key] = record
    }
    trimShortcutRecords()
    record(.commandByKey, context: context, now: now, effects: &effects)
  }

  private mutating func pageSwitched(_ page: Int, via: HintVia, context: HintContext, now: Date, effects: inout [HintEffect]) {
    guard !ledger.tour.isActive else { return }
    recentPages.append((page, now))
    recentPages.removeAll { now.timeIntervalSince($0.at) > pacing.flipWindow }
    if recentPages.count > 12 { recentPages.removeFirst(recentPages.count - 12) }
    if via == .pointer { record(.switchByPointer, context: context, now: now, effects: &effects) }
    // A, B, A, B, A: four flips between the same two pages.
    let tail = recentPages.suffix(pacing.flips + 1).map(\.page)
    if tail.count == pacing.flips + 1, Set(tail).count == 2, zip(tail, tail.dropFirst()).allSatisfy({ $0 != $1 }) {
      recentPages = []
      record(.flipBetweenTwoPages, context: context, now: now, effects: &effects)
    }
  }

  private var inQuietAfterTour: Bool {
    guard let ended = ledger.tourEndedActive else { return false }
    return ledger.activeSeconds - ended < pacing.quietAfterTour
  }

  private mutating func record(_ signal: HintSignal, context: HintContext, now: Date, effects: inout [HintEffect]) {
    // Mastery signals always drop pending deferrals, even while a tour is active (e.g. `.dewAgentAsked` during the tour).
    if signal == .dewAgentAsked || signal == .helpOpened { pendingLookedLost = false }

    if ledger.tour.isActive {
      // Retain at most one confusion or link arrival across the tour so it surfaces after quiet.
      if signal == .lookedLost {
        if let def = HintCatalog.definition(.askDew, in: catalog),
           ledger.records[def.id.rawValue]?.retired == nil,
           !retireIfMastered(def, now: now, effects: &effects) {
          pendingLookedLost = true
        }
        return
      }
      if signal == .linkArrivedInJunkDrawer {
        if let def = HintCatalog.definition(.linksInJunkDrawer, in: catalog),
           ledger.records[def.id.rawValue]?.retired == nil,
           !retireIfMastered(def, now: now, effects: &effects) {
          pendingLinkArrival = true
        }
        return
      }
      // The tour's practice counts for nothing. A real question put to Dew Agent or Help opened during it still counts.
      guard signal == .dewAgentAsked || signal == .helpOpened else { return }
    }
    let key = signal.rawValue
    ledger.totals[key, default: 0] += 1
    ledger.sessionCounts[key, default: 0] += 1
    var times = ledger.recent[key, default: []]
    times.append(now)
    times.removeAll { now.timeIntervalSince($0) > 14 * 86_400 }
    if times.count > 50 { times.removeFirst(times.count - 50) }
    ledger.recent[key] = times

    // If a confusion event or a link's arrival happens during `quietAfterTour`, defer one chance until quiet ends
    // so it doesn't silently expire after 120s while quiet holds tips back.
    if !ledger.tour.isActive, inQuietAfterTour {
      if signal == .lookedLost, let def = HintCatalog.definition(.askDew, in: catalog),
         ledger.records[def.id.rawValue]?.retired == nil,
         !retireIfMastered(def, now: now, effects: &effects) {
        pendingLookedLost = true
      }
      if signal == .linkArrivedInJunkDrawer, let def = HintCatalog.definition(.linksInJunkDrawer, in: catalog),
         ledger.records[def.id.rawValue]?.retired == nil,
         !retireIfMastered(def, now: now, effects: &effects) {
        pendingLinkArrival = true
      }
    }

    for definition in catalog {
      guard ledger.records[definition.id.rawValue]?.retired == nil else { continue }
      // Did what it teaches: retired, shown or not.
      if definition.mastery.contains(signal), retireIfMastered(definition, now: now, effects: &effects) { continue }
      // What it's about just happened: a chance to teach it.
      if definition.on.contains(signal) { openChance(definition, context: context, now: now, effects: &effects) }
    }
  }

  /// Opens deferred `.lookedLost` / `.linkArrivedInJunkDrawer` chances once the tour and `quietAfterTour` have finished.
  private mutating func flushDeferredChances(context: HintContext, now: Date, effects: inout [HintEffect]) {
    guard !ledger.tour.isActive, ledger.setupFinished, context.tipsOn, !inQuietAfterTour else { return }
    if pendingLookedLost {
      pendingLookedLost = false
      if let def = HintCatalog.definition(.askDew, in: catalog) {
        let record = ledger.records[def.id.rawValue] ?? HintRecord()
        if record.retired == nil, !retireIfMastered(def, now: now, effects: &effects),
           (record.notBefore ?? .distantPast) <= now,
           chances[def.id] == nil, showing?.hint != def.id, pending?.hint != def.id {
          chances[def.id] = Chance(openedAt: now, command: nil)
        }
      }
    }
    if pendingLinkArrival {
      if let def = HintCatalog.definition(.linksInJunkDrawer, in: catalog) {
        let record = ledger.records[def.id.rawValue] ?? HintRecord()
        if record.retired != nil || retireIfMastered(def, now: now, effects: &effects) {
          pendingLinkArrival = false
        } else if context.visibleAnchors.contains(.quickButton),
                  (record.notBefore ?? .distantPast) <= now,
                  chances[def.id] == nil, showing?.hint != def.id, pending?.hint != def.id {
          pendingLinkArrival = false
          chances[def.id] = Chance(openedAt: now, command: nil)
        }
      } else {
        pendingLinkArrival = false
      }
    }
  }

  /// The person ran a command, by any way: some hints are set off by one (`onCommands`), some retired by one
  /// (`masteryCommands`).
  private mutating func commandRan(_ id: CommandID, context: HintContext, now: Date, effects: inout [HintEffect]) {
    var counted = false
    for definition in catalog where definition.masteryCommands.contains(id) || definition.onCommands.contains(id) {
      if !counted { ledger.totals[Self.commandKey(id), default: 0] += 1; counted = true }
      guard ledger.records[definition.id.rawValue]?.retired == nil else { continue }
      if definition.masteryCommands.contains(id), retireIfMastered(definition, now: now, effects: &effects) { continue }
      if definition.onCommands.contains(id) { openChance(definition, context: context, now: now, effects: &effects) }
    }
  }

  private static func commandKey(_ id: CommandID) -> String { "command:" + id.rawValue }

  /// Retires a hint whose skill was just used often enough (its signals and commands, added up). True when it did.
  private mutating func retireIfMastered(_ definition: HintDefinition, now: Date, effects: inout [HintEffect]) -> Bool {
    guard !definition.mastery.isEmpty || !definition.masteryCommands.isEmpty else { return false }
    let done = definition.mastery.reduce(0) { $0 + (ledger.totals[$1.rawValue] ?? 0) }
      + definition.masteryCommands.reduce(0) { $0 + (ledger.totals[Self.commandKey($1)] ?? 0) }
    guard done >= definition.masteryCount else { return false }
    var record = ledger.records[definition.id.rawValue] ?? HintRecord()
    retire(&record, .mastered, hint: definition.id, now: now)
    ledger.records[definition.id.rawValue] = record
    chances[definition.id] = nil
    if pending?.hint == definition.id { pending = nil }
    if showing?.hint == definition.id { takeDown(mastered: true, now: now, effects: &effects) }
    return true
  }

  /// A chance to teach a hint, if it has none yet and its rule holds right now.
  private mutating func openChance(_ definition: HintDefinition, context: HintContext, now: Date, effects: inout [HintEffect]) {
    let record = ledger.records[definition.id.rawValue] ?? HintRecord()
    guard record.retired == nil else { return }
    // Precheck saved totals so existing accounts or skippers who already perform a skill retire it silently.
    if retireIfMastered(definition, now: now, effects: &effects) { return }
    guard chances[definition.id] == nil, showing?.hint != definition.id, pending?.hint != definition.id,
          tourAllows(definition), (record.notBefore ?? .distantPast) <= now,
          holds(definition.trigger, context: context, now: now)
    else { return }
    chances[definition.id] = Chance(openedAt: now, command: nil)
  }

  /// A hint that backs up a tour step stays eligible whenever the person has not performed that step themselves
  /// (skipped, left out, or watched via Show me), regardless of whether the tour completed.
  private func tourAllows(_ definition: HintDefinition) -> Bool {
    guard let step = definition.repeatsStep else { return true }
    return !ledger.tour.practiced.contains(step)
  }

  /// The crucial hints don't depend on their moment coming: the ones needed to know how to use Dew all show within the
  /// first few hours. After this much use since the tour, one that was never shown gets its chance at the next calm
  /// moment.
  private mutating func openSafetyNets(context: HintContext, now: Date, effects: inout [HintEffect]) {
    guard pacing.safetyNets, ledger.setupFinished, !ledger.tour.isActive, let since = ledger.tourEndedActive else { return }
    let used = ledger.activeSeconds - since
    for definition in catalog {
      guard let byUse = definition.byUse, used >= byUse, chances[definition.id] == nil, showing?.hint != definition.id,
            pending?.hint != definition.id, (netCooldowns[definition.id] ?? .distantPast) <= now
      else { continue }
      let record = ledger.records[definition.id.rawValue] ?? HintRecord()
      guard record.retired == nil else { continue }
      if retireIfMastered(definition, now: now, effects: &effects) { continue }
      guard record.shows == 0, (record.notBefore ?? .distantPast) <= now, tourAllows(definition),
            holds(definition.netNeeds, context: context, now: now)
      else { continue }
      chances[definition.id] = Chance(openedAt: now, command: nil, fromNet: true)
    }
  }

  private static func shortcutKey(_ hint: HintID, _ command: CommandID) -> String { hint.rawValue + ":" + command.rawValue }

  private mutating func shortcutChance(_ id: CommandID, classic: Bool, now: Date) {
    guard !ledger.tour.isActive else { return }
    let hint: HintID = classic ? .dewWay : .shortcut
    let key = Self.shortcutKey(hint, id)
    var record = ledger.shortcuts[key] ?? HintRecord()
    guard record.retired == nil else { return }
    record.chances.append(now)
    record.chances.removeAll { now.timeIntervalSince($0) > pacing.shortcutWindow }
    if record.chances.count > 10 { record.chances.removeFirst(record.chances.count - 10) }
    ledger.shortcuts[key] = record
    trimShortcutRecords()
    guard record.chances.count >= pacing.shortcutChances, (record.notBefore ?? .distantPast) <= now,
          showing?.hint != hint, pending?.hint != hint
    else { return }
    chances[hint] = Chance(openedAt: now, command: id)
  }

  /// Only so many per-command records are kept: the ones touched longest ago go (last retired, last given a chance; a
  /// record with neither is a key use or two, the cheapest to lose).
  private mutating func trimShortcutRecords() {
    func touched(_ record: HintRecord) -> Date { max(record.retiredAt ?? .distantPast, record.chances.last ?? .distantPast) }
    while ledger.shortcuts.count > max(1, pacing.shortcutRecords),
          let oldest = ledger.shortcuts.min(by: { (touched($0.value), $0.key) < (touched($1.value), $1.key) })?.key {
      ledger.shortcuts[oldest] = nil
    }
  }

  private mutating func retire(_ record: inout HintRecord, _ why: HintRetirement, hint: HintID, now: Date) {
    record.retired = why
    record.retiredAt = now
    guard why == .mastered else { return }
    if let shown = record.lastShown, now.timeIntervalSince(shown) <= pacing.creditWindow {
      // The hint worked: no reason to hold the next one back.
      ledger.backoff = 0
      ledger.unreadStreak = 0
      ledger.stats.count(hint.rawValue, "masteredAfterShown")
    } else if record.shows == 0 {
      ledger.stats.count(hint.rawValue, "masteredUnshown")
    }
  }

  // MARK: - Rules

  private func value(_ stat: HintStat, context: HintContext) -> Int? {
    switch stat {
    case .sessions: return ledger.sessions
    case .activeDays: return ledger.activeDays
    case .distinctKeyCommands: return ledger.keyCommands.count
    default: return context.stats[stat]
    }
  }

  func holds(_ condition: HintCondition, context: HintContext, now: Date) -> Bool {
    switch condition {
    case .count(let signal, let atLeast, let window):
      switch window {
      case .session: return (ledger.sessionCounts[signal.rawValue] ?? 0) >= atLeast
      case .ever: return (ledger.totals[signal.rawValue] ?? 0) >= atLeast
      case .seconds(let seconds):
        return (ledger.recent[signal.rawValue] ?? []).filter { now.timeIntervalSince($0) <= seconds && $0 <= now }.count >= atLeast
      }
    // A number the app didn't give is unknown: the rule doesn't hold.
    case .stat(let stat, let atLeast): return value(stat, context: context).map { $0 >= atLeast } ?? false
    case .statAtMost(let stat, let most): return value(stat, context: context).map { $0 <= most } ?? false
    case .flag(let flag): return context.flags.contains(flag)
    case .all(let conditions): return conditions.allSatisfy { holds($0, context: context, now: now) }
    }
  }

  /// Rechecks the live state predicates (`.stat`, `.statAtMost`, `.flag`) of a condition at settle/display time so a
  /// chance never displays after the workspace, window width, sidebar, split state, or settings moved on.
  func stateHolds(_ condition: HintCondition, context: HintContext) -> Bool {
    switch condition {
    case .count: return true
    case .stat(let stat, let atLeast): return value(stat, context: context).map { $0 >= atLeast } ?? false
    case .statAtMost(let stat, let most): return value(stat, context: context).map { $0 <= most } ?? false
    case .flag(let flag): return context.flags.contains(flag)
    case .all(let conditions): return conditions.allSatisfy { stateHolds($0, context: context) }
    }
  }

  // MARK: - The card on screen

  private func recordKey(_ hint: HintID, _ command: CommandID?) -> (shortcut: Bool, key: String) {
    if let command, hint == .shortcut || hint == .dewWay { return (true, Self.shortcutKey(hint, command)) }
    return (false, hint.rawValue)
  }

  private func storedRecord(_ hint: HintID, _ command: CommandID?) -> HintRecord {
    let (shortcut, key) = recordKey(hint, command)
    return (shortcut ? ledger.shortcuts[key] : ledger.records[key]) ?? HintRecord()
  }

  private mutating func setRecord(_ record: HintRecord, _ hint: HintID, _ command: CommandID?) {
    let (shortcut, key) = recordKey(hint, command)
    if shortcut { ledger.shortcuts[key] = record } else { ledger.records[key] = record }
  }

  private mutating func presented(_ token: Int, now: Date) {
    guard var card = showing, card.token == token, card.presentedAt == nil else { return }
    card.presentedAt = now
    var record = storedRecord(card.hint, card.command)
    record.shows += 1
    record.lastShown = now
    setRecord(record, card.hint, card.command)
    // Presenting the Skip tour receipt uses up `ask-dew`'s 15-minute net (needs `shows == 0`), leaving `lastShown`
    // nil so later mastery isn't miscounted as `masteredAfterShown`. `.lookedLost` still triggers `ask-dew`.
    if card.hint == .tourSkipped {
      var askRecord = ledger.records[HintID.askDew.rawValue] ?? HintRecord()
      if askRecord.shows == 0 {
        askRecord.shows = 1
        ledger.records[HintID.askDew.rawValue] = askRecord
        card.bumpedAskDewShows = true
      }
    }
    showing = card
    ledger.impressions.append(now)
    ledger.impressions.removeAll { now.timeIntervalSince($0) > 7 * 86_400 }
    ledger.lastImpressionActive = ledger.activeSeconds
    ledger.stats.count(card.hint.rawValue, "shown")
  }

  private mutating func ended(_ token: Int, _ ending: HintEnding, visibleFor: TimeInterval, now: Date) {
    guard let card = showing, card.token == token else { return }
    showing = nil
    chances[card.hint] = nil
    guard card.presentedAt != nil else { return }
    var record = storedRecord(card.hint, card.command)
    switch ending {
    case .gotIt:
      // Dismissed once, never again.
      retire(&record, .gotIt, hint: card.hint, now: now)
      ledger.unreadStreak = visibleFor < pacing.readTime ? ledger.unreadStreak + 1 : 0
      ledger.lastImpressionActive = ledger.activeSeconds
      ledger.stats.count(card.hint.rawValue, "gotIt")
    case .later:
      if card.hint == .tourSkipped {
        retire(&record, .gotIt, hint: card.hint, now: now)
      } else {
        record.laters += 1
        if record.laters > pacing.laterDelays.count {
          retire(&record, .later, hint: card.hint, now: now)
        } else {
          record.notBefore = now.addingTimeInterval(pacing.laterDelays[record.laters - 1])
        }
      }
      ledger.unreadStreak = 0
      ledger.lastImpressionActive = ledger.activeSeconds
      ledger.stats.count(card.hint.rawValue, "later")
    case .withdrawn:
      withdrawn(&record, card: card, visibleFor: visibleFor, now: now)
    }
    setRecord(record, card.hint, card.command)
    backOffIfIgnored()
  }

  /// Hints left alone in a row: the gap steps up.
  private mutating func backOffIfIgnored() {
    guard ledger.unreadStreak >= pacing.unreadStreakToBackOff else { return }
    ledger.unreadStreak = 0
    ledger.backoff = min(pacing.gaps.count - 1, ledger.backoff + 1)
  }

  /// Takes the card down for a reason that isn't the person's choice: a quiet moment began, or they just did what it
  /// teaches. `blameless`: Tips went off or the tour started, which says nothing about the hint: it is only counted.
  private mutating func takeDown(mastered: Bool, blameless: Bool = false, now: Date, effects: inout [HintEffect]) {
    guard let card = showing else { return }
    showing = nil
    chances[card.hint] = nil
    effects.append(.withdraw(token: card.token, mastered: mastered))
    guard let presentedAt = card.presentedAt else { return }
    if mastered || blameless {
      // The gap still counts from now: a hint that stayed up a long while never means the next one comes at once.
      ledger.lastImpressionActive = ledger.activeSeconds
      if blameless { ledger.stats.count(card.hint.rawValue, "withdrawn") }
      return
    }
    var record = storedRecord(card.hint, card.command)
    withdrawn(&record, card: card, visibleFor: now.timeIntervalSince(presentedAt), now: now)
    setRecord(record, card.hint, card.command)
    backOffIfIgnored()
  }

  /// A hint hidden by its moment passing (a quiet moment, its control or window gone). It never retires a hint: it
  /// comes back at its next moment, not before `hiddenDelay` once it was seen. Too soon to have been seen: as if it never
  /// showed, and it may come back in a while.
  private mutating func withdrawn(_ record: inout HintRecord, card: Showing, visibleFor: TimeInterval, now: Date) {
    ledger.stats.count(card.hint.rawValue, "withdrawn")
    guard visibleFor < pacing.seenTime else {
      record.hides += 1
      record.notBefore = now.addingTimeInterval(pacing.hiddenDelay)
      ledger.unreadStreak += 1
      ledger.lastImpressionActive = ledger.activeSeconds
      return
    }
    record.shows = max(0, record.shows - 1)
    record.notBefore = now.addingTimeInterval(pacing.withdrawnDelay)
    ledger.impressions = card.impressionsBefore
    ledger.lastImpressionActive = card.lastImpressionActiveBefore
    if card.bumpedAskDewShows, var askRecord = ledger.records[HintID.askDew.rawValue], askRecord.shows == 1, askRecord.lastShown == nil {
      askRecord.shows = 0
      ledger.records[HintID.askDew.rawValue] = askRecord
    }
  }

  private mutating func reset(now: Date, effects: inout [HintEffect]) {
    takeDown(mastered: false, blameless: true, now: now, effects: &effects)
    pending = nil
    chances = [:]
    netCooldowns = [:]
    recentPages = []
    pendingLookedLost = false
    pendingLinkArrival = false
    ledger.records = [:]
    ledger.shortcuts = [:]
    ledger.totals = [:]
    ledger.recent = [:]
    ledger.sessionCounts = [:]
    ledger.keyCommands = []
    ledger.tour.practiced = []
    ledger.backoff = 0
    ledger.unreadStreak = 0
    // `impressions` and `lastImpressionActive` stay: starting over never makes a hint pop up at once.
  }

  // MARK: - What to show

  /// The moments a card already up gives way to (a click or a resize isn't one: it stays, the app moves it).
  public static let withdrawing: HintBusy = [.typing, .modal, .focusMode, .miniWindow, .privatePage, .media, .inactive, .agent, .attention]
  /// The sidebar footer strip covers nothing, so it stays through typing, a video and Dew leaving the front; it gives
  /// way to the rest as a card does (and goes with the sidebar or the footer, the
  /// app's to say).
  public static let stripWithdrawing: HintBusy = withdrawing.subtracting([.typing, .media, .inactive])

  private func withdrawing(_ hint: HintID) -> HintBusy {
    HintCatalog.definition(hint, in: catalog)?.style == .compact ? Self.stripWithdrawing : Self.withdrawing
  }

  /// What holds this hint back right now: the busy moments, less the ones it's about (a hint about the video that
  /// just began isn't held back by the video).
  private func busy(_ context: HintContext, for hint: HintID) -> HintBusy {
    context.busy.subtracting(HintCatalog.definition(hint, in: catalog)?.ignores ?? [])
  }

  private func mayShowAtAll(_ context: HintContext) -> Bool {
    context.tipsOn && ledger.setupFinished && !ledger.tour.isActive
  }

  private func paceAllows(_ context: HintContext, now: Date, bypassesQuiet: Bool = false) -> Bool {
    let gap = pacing.gaps[min(max(ledger.backoff, 0), pacing.gaps.count - 1)]
    if let last = ledger.lastImpressionActive, ledger.activeSeconds - last < gap { return false }
    if !bypassesQuiet {
      if let ended = ledger.tourEndedActive, ledger.activeSeconds - ended < pacing.quietAfterTour { return false }
      if let started = ledger.sessionStartedAt, now.timeIntervalSince(started) < pacing.quietAfterLaunch { return false }
    }
    let today = ledger.impressions.filter { now.timeIntervalSince($0) < 86_400 }.count
    return today < (context.reduceHints ? pacing.perDayReduced : pacing.perDay)
  }

  private func mayShow(_ definition: HintDefinition, chance: Chance, context: HintContext, now: Date) -> Bool {
    let record = storedRecord(definition.id, chance.command)
    guard record.retired == nil, (record.notBefore ?? .distantPast) <= now, tourAllows(definition) else { return false }
    if context.reduceHints, !definition.showsWhenReduced { return false }
    if definition.style == .compact, !context.flags.contains(.sidebarFooterFree) { return false }
    if let anchor = definition.anchor, !context.visibleAnchors.contains(anchor) { return false }
    let liveCondition = chance.fromNet ? definition.netNeeds : definition.trigger
    if !stateHolds(liveCondition, context: context) { return false }
    return true
  }

  /// The open chance to take next: quiet-ready chances first (so a busy-blocked tip never starves one that ignores that
  /// busy bit, like Pop out during media), then highest priority, then oldest.
  private func bestChance(context: HintContext, now: Date) -> (HintDefinition, Chance)? {
    let candidates = chances.compactMap { id, chance -> (HintDefinition, Chance)? in
      guard let definition = HintCatalog.definition(id, in: catalog),
            paceAllows(context, now: now, bypassesQuiet: chance.bypassesQuiet),
            mayShow(definition, chance: chance, context: context, now: now)
      else { return nil }
      return (definition, chance)
    }
    return candidates.min { a, b in
      let aReady = busy(context, for: a.0.id).isEmpty
      let bReady = busy(context, for: b.0.id).isEmpty
      if aReady != bReady { return aReady }
      if a.0.priority != b.0.priority { return a.0.priority > b.0.priority }
      if a.1.openedAt != b.1.openedAt { return a.1.openedAt < b.1.openedAt }
      return a.0.id.rawValue < b.0.id.rawValue
    }
  }

  private mutating func arbitrate(context: HintContext, now: Date, effects: inout [HintEffect]) {
    // 1. The card that's up, when the moment stopped being right (or Reduce hints turned on for a shortcut nudge).
    if let card = showing {
      let reducedOut = context.reduceHints && HintCatalog.definition(card.hint, in: catalog)?.showsWhenReduced == false
      if !mayShowAtAll(context) || reducedOut {
        takeDown(mastered: false, blameless: true, now: now, effects: &effects)
      } else if !busy(context, for: card.hint).intersection(withdrawing(card.hint)).isEmpty {
        takeDown(mastered: false, now: now, effects: &effects)
      }
    }
    if !mayShowAtAll(context) {
      pending = nil
      chances = [:]
      return
    }
    chances = chances.filter { now.timeIntervalSince($0.value.openedAt) <= pacing.chanceLifetime }

    // 2. The hint that was waiting for things to settle.
    if let waiting = pending {
      guard let chance = chances[waiting.hint], let definition = HintCatalog.definition(waiting.hint, in: catalog),
            mayShow(definition, chance: chance, context: context, now: now), showing == nil,
            chance.command == waiting.command, paceAllows(context, now: now, bypassesQuiet: chance.bypassesQuiet)
      else {
        pending = nil
        if let waitingChance = chances[waiting.hint], let def = HintCatalog.definition(waiting.hint, in: catalog),
           !mayShow(def, chance: waitingChance, context: context, now: now) {
          // Keep the chance alive while its anchor/state might still come back within chanceLifetime, unless retired.
          let record = storedRecord(def.id, waitingChance.command)
          if record.retired != nil { chances[waiting.hint] = nil }
        }
        return arbitrate(context: context, now: now, effects: &effects)
      }
      // A more important (or ready vs busy-blocked) chance that opened while this one was settling goes first.
      if let (better, betterChance) = bestChance(context: context, now: now),
         better.id != definition.id,
         (better.priority > definition.priority || (!busy(context, for: definition.id).isEmpty && busy(context, for: better.id).isEmpty)) {
        pending = Pending(token: nextToken, hint: better.id, command: betterChance.command, dueAt: now.addingTimeInterval(pacing.settle))
        nextToken += 1
        effects.append(.wake(after: pacing.settle))
        return
      }
      if now < waiting.dueAt {
        effects.append(.wake(after: waiting.dueAt.timeIntervalSince(now)))
      } else if busy(context, for: waiting.hint).isEmpty {
        pending = nil
        showing = Showing(token: waiting.token, hint: waiting.hint, command: waiting.command, presentedAt: nil,
                          impressionsBefore: ledger.impressions, lastImpressionActiveBefore: ledger.lastImpressionActive)
        effects.append(.present(HintPresentation(token: waiting.token, hint: waiting.hint, command: waiting.command)))
      } else {
        pending?.dueAt = now.addingTimeInterval(pacing.retry)
        effects.append(.wake(after: pacing.retry))
      }
      return
    }

    // 3. Nothing up, nothing waiting: the best chance, if it's time for one.
    guard showing == nil, !chances.isEmpty else { return }
    guard let (definition, chance) = bestChance(context: context, now: now) else {
      // Only retry on a timer if some pace-eligible open chance's anchor is actually visible (waiting on a busy moment);
      // hidden anchors wait silently for `.contextChanged` instead of polling every 5 s while idle.
      let anyAnchorVisible = chances.contains { id, chance in
        guard paceAllows(context, now: now, bypassesQuiet: chance.bypassesQuiet),
              let def = catalog.first(where: { $0.id == id }) else { return false }
        return def.anchor.map { context.visibleAnchors.contains($0) } ?? true
      }
      if anyAnchorVisible { effects.append(.wake(after: pacing.retry)) }
      return
    }
    pending = Pending(token: nextToken, hint: definition.id, command: chance.command, dueAt: now.addingTimeInterval(pacing.settle))
    nextToken += 1
    effects.append(.wake(after: pacing.settle))
  }
}
