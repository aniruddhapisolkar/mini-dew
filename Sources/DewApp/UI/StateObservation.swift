import AppKit
import DewCore
import Observation
import ObjectiveC

/// The app's update loop (docs/app-ui.md): a view reads the state it shows inside `read`; when any of it
/// changes, `changed` runs once, later in the same run-loop turn, before AppKit lays out and Core Animation commits,
/// with the animation the change was made under (`AnimationTransaction.current` at the time of the change, the app's
/// transaction). Then it reads again.
@MainActor
final class StateObservation {
  private let read: @MainActor () -> Void
  private let changed: @MainActor (Animation?) -> Void
  private var cancelled = false
  private var pending = false
  private var motion: Animation?
  /// The changing transaction's flags, while `changed` runs (`AnimationTransaction.flags` at the time of the change).
  private(set) var flags: AnimationTransaction.Flags = []
  /// Where it was made (`DEW_COUNTS=1` counts its fires by it).
  private let site: String
  /// For `init(value:…)`: whether what it reads changed since `changed` last ran (nil: always run).
  private let isNew: (() -> Bool)?
  /// For `init(value:…)`: takes what it reads now as what the view shows (`resync`).
  private let take: (() -> Void)?

  /// Starts observing: `read` runs now (registering what it reads), `changed` doesn't.
  init(read: @escaping @MainActor () -> Void, changed: @escaping @MainActor (Animation?) -> Void,
       fileID: String = #fileID, line: Int = #line) {
    self.read = read
    self.changed = changed
    site = Self.site(fileID, line)
    isNew = nil
    take = nil
    track()
  }

  /// Observes `value` and runs `changed` only when it's different from what it was the last time (`.onChange(of:)`):
  /// an observation fires on every write of what it read, a write of the same value too (a page re-measuring the same
  /// colors or title while it runs), and each fire otherwise laid its view out again.
  ///
  /// The tracked reading inside `withObservationTracking` is captured once per init / fire and reused for equality
  /// comparison (avoiding a 2nd `value()` call on init and on every fire).
  init<Value: Equatable>(value: @escaping @MainActor () -> Value, changed: @escaping @MainActor (Animation?) -> Void,
                         fileID: String = #fileID, line: Int = #line) {
    let state = ValueState<Value>()
    self.read = { state.latest = value() }
    self.changed = changed
    let site = Self.site(fileID, line)
    self.site = site
    isNew = {
      guard let now = state.latest else { return false }
      guard now != state.last else { return false }
      if ViewCounts.isOn, let a = now as? Reads, let b = state.last as? Reads, let field = a.firstDifference(from: b) {
        ViewCounts.changedFields["\(site)#\(field)", default: 0] += 1
      }
      state.last = now
      return true
    }
    take = { state.last = value() }
    track()
    state.last = state.latest
  }

  /// As `init(value:changed:)`, and its first reading is the one it tracks: `first` gets that value, for the view to
  /// take as what it shows (a reused sidebar row read it twice more: once to compare with, once to see what changed
  /// since it was handed its page).
  init<Value: Equatable>(value: @escaping @MainActor () -> Value, first: (Value) -> Void,
                         changed: @escaping @MainActor (Animation?) -> Void, fileID: String = #fileID, line: Int = #line) {
    let state = ValueState<Value>()
    self.read = { state.latest = value() }
    self.changed = changed
    let site = Self.site(fileID, line)
    self.site = site
    isNew = {
      guard let now = state.latest else { return false }
      guard now != state.last else { return false }
      if ViewCounts.isOn, let a = now as? Reads, let b = state.last as? Reads, let field = a.firstDifference(from: b) {
        ViewCounts.changedFields["\(site)#\(field)", default: 0] += 1
      }
      state.last = now
      return true
    }
    take = { state.last = value() }
    track()
    state.last = state.latest
    if let last = state.last { first(last) }
  }

  /// As `init(value:first:changed:)`, passing the already-read changed value directly into `onChange` so callers don't
  /// re-evaluate `value()` a second time inside the change handler (3× → 1× reads per fire). Note that `onChange`
  /// receives the value captured during tracking (when `trackingDepth > 0`); callers whose reading depends on
  /// `trackingDepth == 0` under a synchronous `fireNow()` should keep `changed:`.
  init<Value: Equatable>(value: @escaping @MainActor () -> Value, first: ((Value) -> Void)? = nil,
                         onChange: @escaping @MainActor (Value, Animation?) -> Void,
                         fileID: String = #fileID, line: Int = #line) {
    let state = ValueState<Value>()
    self.read = { state.latest = value() }
    self.changed = { motion in
      guard let current = state.last else { return }
      onChange(current, motion)
    }
    let site = Self.site(fileID, line)
    self.site = site
    isNew = {
      guard let now = state.latest else { return false }
      guard now != state.last else { return false }
      if ViewCounts.isOn, let a = now as? Reads, let b = state.last as? Reads, let field = a.firstDifference(from: b) {
        ViewCounts.changedFields["\(site)#\(field)", default: 0] += 1
      }
      state.last = now
      return true
    }
    take = { state.last = value() }
    track()
    state.last = state.latest
    if let last = state.last { first?(last) }
  }

  /// Holds the tracked reading (`latest`) and the last delivered value (`last`) for `init(value:…)`.
  private final class ValueState<Value> {
    var last: Value?
    var latest: Value?
  }

  /// Observations reading inside their tracking now (`withObservationTracking`'s `read`): what's read there is tracked
  /// on them, so a shared reading (`RowInputs`) doesn't read its own sources then.
  private(set) static var trackingDepth = 0

  /// For `init(value:…)`: the view has just laid itself out from the state as it is now (a layout forced mid-turn), so
  /// that's the value to compare the next change with: a value that went A → B → A in one turn with the view laid out at
  /// B otherwise compared A with A at the turn's end and left the view at B.
  func resync() { take?() }

  private static func site(_ fileID: String, _ line: Int) -> String {
    "\((fileID as NSString).lastPathComponent.replacingOccurrences(of: ".swift", with: "")):\(line)"
  }

  func cancel() { cancelled = true }

  /// Tests only (`UIRowWakeTests.swift`): a change reached it and its `changed` waits for the update flush.
  var pendingForTesting: Bool { pending && !cancelled }
  /// Tests only: not canceled (it still runs on the next change).
  var liveForTesting: Bool { !cancelled }

  private func track() {
    guard !cancelled else { return }
    Self.trackingDepth += 1
    defer { Self.trackingDepth -= 1 }
    withObservationTracking { read() } onChange: { [weak self] in
      // Called as the value is about to change, on the thread that changes it (the main thread for app state).
      MainActor.assumeIsolated {
        guard let self, !self.cancelled, !self.pending else { return }
        self.pending = true
        self.motion = AnimationTransaction.current
        self.flags = AnimationTransaction.flags
        UpdateCycle.shared.enqueue { [weak self] in self?.fire() }
      }
    }
  }

  /// Runs a pending `changed` now, not at the turn's end: for a layout pass that comes first (a forced layout earlier in
  /// the same turn), so it lays out under the change's animation. Its queued run then does nothing.
  func fireNow() { fire() }

  private func fire() {
    guard pending, !cancelled else { return }
    pending = false
    let motion = self.motion
    self.motion = nil
    track()
    if ViewCounts.isOn { ViewCounts.fires[site, default: 0] += 1 }
    // Unchanged (a write of the same value): nothing to redo.
    if let isNew, !isNew() {
      flags = []
      if ViewCounts.isOn { ViewCounts.unchangedFires[site, default: 0] += 1 }
      return
    }
    if ViewCounts.isOn {
      // Who marks the shell for layout names this observation (`ViewCounts.laidOutFor`).
      let outer = ViewCounts.firingSite
      ViewCounts.firingSite = site
      changed(motion)
      ViewCounts.firingSite = outer
    } else {
      changed(motion)
    }
    flags = []
  }
}

/// Runs the app's pending view updates once per run-loop turn, just before the turn goes to sleep and before AppKit's
/// display cycle and Core Animation's commit (a `beforeWaiting` observer ordered ahead of both): changes made in one
/// turn reach the screen in the same frame.
///
/// A change made after this turn's flush (in AppKit's layout or display, which run after it: a New Page's backdrop made
/// in the root's layout writes the palette as it appears) wakes the run loop, so the next turn flushes it at once. It
/// waited for the next event or timer: the ui E2E's empty workspace showed the frame in the old palette, and its
/// "Marked as done" toast not yet fading in, until the test's own 0.4 s timer woke the app.
@MainActor
final class UpdateCycle {
  static let shared = UpdateCycle()

  private var queue: [@MainActor () -> Void] = []
  private var observer: CFRunLoopObserver?
  private var turnObserver: CFRunLoopObserver?
  /// Whether the run-loop observers are currently attached (`arm()` on enqueue, `disarm()` once a turn ends idle):
  /// avoids invoking Swift closures on every idle CEF pump run-loop cycle when no UI observations are pending.
  private var armed = false
  /// This turn's `beforeWaiting` flush has run: what's queued from now on waits for another turn.
  private var flushedThisTurn = false
  /// For each run loop running inside another (a modal, a pump's `CFRunLoopRunInMode`, and each event AppKit waits
  /// for): the outer one's `flushedThisTurn` as it entered, put back as it exits. Without it the exit's flush marks the
  /// turn flushed, so after a nested run loop ends each enqueue in the outer callout wakes one turn its own
  /// `beforeWaiting` would flush anyway; an outer turn that had flushed still wakes for late work.
  private var outerFlushed: [Bool] = []
  /// A wake-up is posted for this turn's late work (one is enough).
  private var wakePosted = false
  /// True while `observer` (`beforeWaiting` / `exit`) is executing. Core Foundation suppresses re-entrant callbacks
  /// on a firing observer, so a nested run loop opened by an update fires `turnObserver`'s `.entry` without a matching
  /// `observer` `.exit`; skip `.entry` pushes while `inObserver` is set so `outerFlushed` stays balanced.
  private var inObserver = false

  private init() {
    // AppKit's display cycle (layout, display) and CA's commit observe beforeWaiting at orders ~1,999,000 / 2,000,000.
    observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
                                                  true, 1_000_000) { _, activity in
      MainActor.assumeIsolated {
        if activity == .exit { UpdateCycle.shared.flushOnExit() } else { UpdateCycle.shared.flushForTurn() }
      }
    }
    // A new turn (or one woken): what's queued now is flushed before it sleeps.
    let starts = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.beforeTimers.rawValue | CFRunLoopActivity.afterWaiting.rawValue
    turnObserver = CFRunLoopObserverCreateWithHandler(nil, starts, true, 0) { _, activity in
      MainActor.assumeIsolated {
        let cycle = UpdateCycle.shared
        if activity == .entry, !cycle.inObserver { cycle.outerFlushed.append(cycle.flushedThisTurn) }
        cycle.flushedThisTurn = false
      }
    }
  }

  private func arm() {
    guard !armed else { return }
    armed = true
    let loop = CFRunLoopGetMain()
    if let observer { CFRunLoopAddObserver(loop, observer, .commonModes) }
    if let turnObserver { CFRunLoopAddObserver(loop, turnObserver, .commonModes) }
    // If armed late in an otherwise idle turn (after order 1_000_000, e.g. inside AppKit's display cycle), ensure the
    // run loop wakes immediately to flush on the next turn rather than sleeping until an external event.
    CFRunLoopWakeUp(loop)
  }

  private func disarm() {
    guard armed else { return }
    armed = false
    let loop = CFRunLoopGetMain()
    if let observer { CFRunLoopRemoveObserver(loop, observer, .commonModes) }
    if let turnObserver { CFRunLoopRemoveObserver(loop, turnObserver, .commonModes) }
  }

  /// Updates waiting for a flush (`DEW_COUNTS=1`'s command bar commit lines, `CommandBarCommits`).
  var pendingCount: Int { queue.count }
  /// Whether the run-loop observers are currently attached (for regression tests checking idle disarming).
  var isArmedForTesting: Bool { armed }
  /// Depth of the nested-run-loop state stack (for regression tests verifying balanced nested flushes).
  var outerFlushedDepthForTesting: Int { outerFlushed.count }
  /// Whether the run-loop flush observer (`beforeWaiting` / `exit`) is currently executing (for regression tests).
  var isInObserverForTesting: Bool { inObserver }

  func enqueue(_ update: @escaping @MainActor () -> Void) {
    queue.append(update)
    arm()
    if flushedThisTurn { wakeForNextTurn() }
  }

  /// The run loop goes round once more (it doesn't sleep until the next event): its `beforeWaiting` flushes what's queued.
  /// Not past `maxChainedWakes` turns in a row that each left work for the next: a view writing what it shows in its own
  /// layout would otherwise keep the app turning with nothing new (that work waits for the next event, as all of it did).
  private func wakeForNextTurn() {
    guard !wakePosted else { return }
    guard chainedWakes < Self.maxChainedWakes else {
      if ViewCounts.isOn { ViewCounts.fires["UpdateCycle.wakeChainCut", default: 0] += 1 }
      return
    }
    wakePosted = true
    chainedWakes += 1
    CFRunLoopWakeUp(CFRunLoopGetMain())
  }

  private static let maxChainedWakes = 16
  /// Turns in a row woken for work the turn before left.
  private var chainedWakes = 0

  /// The `beforeWaiting` flush: after it, work queued this turn needs another turn.
  private func flushForTurn() {
    if queue.isEmpty && !wakePosted && outerFlushed.isEmpty {
      chainedWakes = 0
      flushedThisTurn = false
      disarm()
      return
    }
    // A turn the last one didn't wake for its work: a chain of woken turns has ended.
    if !wakePosted { chainedWakes = 0 }
    wakePosted = false
    inObserver = true
    defer { inObserver = false }
    flush()
    flushedThisTurn = true
  }

  /// The run loop exits (it may not have reached `beforeWaiting`): what's queued runs now, and the loop it ran inside
  /// is back as it was, flushed or not. A wake posted stays posted (its message wakes the next sleep), so the chain
  /// count and the 16-wake cap carry on from the next `beforeWaiting`.
  private func flushOnExit() {
    inObserver = true
    defer { inObserver = false }
    flush()
    flushedThisTurn = outerFlushed.popLast() ?? false
    if queue.isEmpty && !wakePosted && outerFlushed.isEmpty && !flushedThisTurn {
      chainedWakes = 0
      disarm()
    }
  }

  /// Runs every pending update now (also those queued while flushing), up to 8 rounds of them: what's queued past that
  /// runs on the next turn, which is woken for it (it waited for the next event), so a chain of updates that each start
  /// the next can't hold the turn.
  func flush() {
    var rounds = 0
    while !queue.isEmpty, rounds < 8 {
      let batch = queue
      queue.removeAll()
      for update in batch { update() }
      rounds += 1
    }
    if !queue.isEmpty {
      if ViewCounts.isOn { ViewCounts.fires["UpdateCycle.carriedOver", default: 0] += 1 }
      wakeForNextTurn()
    }
  }
}

/// What a view read, compared as a whole (for `StateObservation(value:…)`): values by `==`, objects by identity (`same`).
struct Reads: Equatable {
  private var values: [any Equatable] = []

  mutating func add<T: Equatable>(_ value: T) { values.append(value) }
  /// An object by identity (a tab, a workspace): another one with the same fields is still another one; one freed
  /// since reads as different (a new one at its address isn't it).
  mutating func same(_ object: AnyObject?) { values.append(Same(object)) }

  private struct Same: Equatable {
    weak var object: AnyObject?
    let isNil: Bool
    init(_ object: AnyObject?) { self.object = object; isNil = object == nil }
    static func == (lhs: Same, rhs: Same) -> Bool {
      if lhs.isNil || rhs.isNil { return lhs.isNil && rhs.isNil }
      guard let a = lhs.object, let b = rhs.object else { return false }
      return a === b
    }
  }

  /// The first field that differs (by its place in the order it was read), for `DEW_COUNTS=1`; -1 when another
  /// number of fields was read (a branch reading other state). A branch reading as many other fields names a place, not
  /// the same field.
  func firstDifference(from other: Reads) -> Int? {
    guard values.count == other.values.count else { return -1 }
    for (i, (a, b)) in zip(values, other.values).enumerated() where !Self.equal(a, b) { return i }
    return nil
  }

  static func == (lhs: Reads, rhs: Reads) -> Bool {
    guard lhs.values.count == rhs.values.count else { return false }
    for (a, b) in zip(lhs.values, rhs.values) where !equal(a, b) { return false }
    return true
  }

  private static func equal(_ a: any Equatable, _ b: any Equatable) -> Bool {
    func open<T: Equatable>(_ x: T) -> Bool { (b as? T) == x }
    return open(a)
  }
}

extension NSTextField {
  /// Sets `text` only when it's another than the one last set this way: setting a field's words, the same ones too,
  /// lays the window out again (a downloads row on every progress tick).
  func setIfChanged(_ text: NSAttributedString) {
    if let last = objc_getAssociatedObject(self, &lastTextKey) as? NSAttributedString, last.isEqual(to: text) { return }
    objc_setAssociatedObject(self, &lastTextKey, text, .OBJC_ASSOCIATION_RETAIN)
    attributedStringValue = text
  }
}

nonisolated(unsafe) private var lastTextKey: UInt8 = 0
