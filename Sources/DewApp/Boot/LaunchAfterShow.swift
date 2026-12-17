import AppKit
import QuartzCore

/// Launch work that the window's first picture and the first typed key don't need: it waits until the main run loop has
/// committed the turn the window was shown in (Core Animation's observer at order 2,000,000 on these activities, as
/// observed; this one runs at 2,000,001, as `AppState.syncEngineVisibilityAfterCommit` does), so the first frame isn't
/// held for it (launch split 2026-11-15: window shown → end of that turn ~82 ms, all of it after the show).
///
/// The steps run once, in the order they were added, at that commit, or sooner if an account switch starts first. What
/// the first picture or the first key needs runs in the turn (`inTurn`).
/// `DEW_AFTER_SHOW_SAME_TURN=1` runs them in the turn, as before; so does `DEW_LAUNCH_FRAME_OLD=1` (the lane's ladder:
/// an earlier change switched off switches this one off too).
///
/// Background services the window doesn't show (`service`: the backend's and sync's start, Hindsight's watch, the
/// services' timers, the crash-report look, the Dock icon) wait with them, ahead of them (they started before the window
/// was made). `DEW_SERVICES_SAME_TURN=1` starts those where they always started; so does either switch above (ladder).
@MainActor
final class LaunchAfterShow {
  enum Trigger: String {
    /// After the first Core Animation commit (the default).
    case commit
    /// An account switch started before it.
    case accountSwitch
    /// In the turn: the kill switch, or not a launch (an account switch's windows).
    case sameTurn
    /// No run-loop observer could be made: in the turn.
    case noObserver
  }

  /// What the last run did (E2E, diagnostics): when it was scheduled and ran, what ran it, each step's ms.
  struct Report {
    var deferred = false
    var scheduledAt: CFTimeInterval?
    var ranAt: CFTimeInterval?
    var trigger: Trigger?
    var steps: [(name: String, ms: Double)] = []
  }

  /// The kill switch, read once: the steps run in the turn the window was shown in.
  static let sameTurn: Bool = {
    let env = ProcessInfo.processInfo.environment["DEW_AFTER_SHOW_SAME_TURN"]?.lowercased()
    return env == "1" || env == "true" || env == "yes" || MainWindowController.launchFrameOld
  }()

  /// The services' kill switch, read once: they start where they always did, before the window is made. Also on with
  /// `sameTurn` (the lane's ladder).
  static let servicesSameTurn: Bool = {
    let env = ProcessInfo.processInfo.environment["DEW_SERVICES_SAME_TURN"]?.lowercased()
    return env == "1" || env == "true" || env == "yes" || sameTurn
  }()

  /// The last launch's (or account switch's) run.
  private(set) static var last = Report()
  /// The launch's own run (the first), once it has run.
  private(set) static var launch: Report?

  private let deferred: Bool
  private var steps: [(name: String, run: () -> Void)] = []
  private var observer: CFRunLoopObserver?
  private var ran = false
  private var report = Report()

  /// `deferred` false: `schedule` runs the steps at once.
  init(deferred: Bool) {
    self.deferred = deferred && !Self.sameTurn
    report.deferred = self.deferred
  }

  /// A step, by a short name (the report's).
  func add(_ name: String, _ run: @escaping () -> Void) {
    steps.append((name, run))
  }

  /// A background service's start: queued (first, as they're added before the window's steps) when this run waits and
  /// the services' switch is off; else run now, where it always ran, and reported as "(in place)".
  func service(_ name: String, _ run: @escaping () -> Void) {
    guard defersServices else {
      let t0 = CACurrentMediaTime()
      run()
      report.steps.append(("\(name) (in place)", (CACurrentMediaTime() - t0) * 1000))
      return
    }
    add(name, run)
  }

  /// Whether `service` steps wait for the first frame (this run waits, and their switch is off).
  var defersServices: Bool { deferred && !Self.servicesSameTurn }

  /// A step the first picture or the first key needs: run now when the others wait, else queued with them, so the kill
  /// switch keeps the old order.
  func inTurn(_ name: String, _ run: @escaping () -> Void) {
    guard deferred else { return add(name, run) }
    let t0 = CACurrentMediaTime()
    run()
    report.steps.append(("\(name) (in the turn)", (CACurrentMediaTime() - t0) * 1000))
  }

  /// Runs the steps after this turn's Core Animation commit, or now when not deferred.
  func schedule() {
    report.scheduledAt = CACurrentMediaTime()
    Self.last = report
    guard deferred else { return runNow(.sameTurn) }
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    // Order 2,000,010: strictly after Core Animation's commit (2,000,000), DewBrowser's ghost detach (2,000,001),
    // Chromium's occlusion update (2,000,002), and DewMessagePump's post-commit continuation (2,000,005), so deferred
    // launch services never starve the first page's compositor un-occlusion or paint.
    guard let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_010, { [weak self] _, _ in
      MainActor.assumeIsolated { self?.runNow(.commit) }
    }) else { return runNow(.noObserver) }
    self.observer = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  /// Runs once immediately before the deferred steps (not recorded as a named step in `report.steps`).
  var beforeSteps: (@MainActor () -> Void)?

  /// Runs the steps now if they haven't run (an account switch); then nothing.
  func runNow(_ trigger: Trigger) {
    guard !ran else { return }
    ran = true
    if let observer { CFRunLoopObserverInvalidate(observer) }
    observer = nil
    beforeSteps?()
    beforeSteps = nil
    observer = nil
    report.trigger = trigger
    report.ranAt = CACurrentMediaTime()
    let pending = steps
    steps = []
    for step in pending {
      let t0 = CACurrentMediaTime()
      step.run()
      report.steps.append((step.name, (CACurrentMediaTime() - t0) * 1000))
    }
    Self.last = report
    if Self.launch == nil { Self.launch = report }
  }
}
