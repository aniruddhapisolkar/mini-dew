import Foundation

// MARK: - Scheduling
//
// Shell state has a handful of short, cancellable delays (override-mode sidebar reveal 0.08 s,
// toast auto-dismiss 1.5/2.5 s, "Clear all" reveal 0.4 s, right-panel two-step open 10 ms).
// A `Task { try? await Task.sleep(...); action }` would not do: the `try?` swallows `CancellationError`, so
// `cancel()` would make the action run immediately instead of suppressing it.
//
// Every delayed action here goes through `ShellScheduler`: `ClockScheduler` for the app (sleeps on
// an injected `Clock`, and a canceled sleep returns without running the action) and
// `ManualScheduler` for tests/previews (virtual time advanced explicitly, no real sleeping).

/// Cancellable handle for an action scheduled on a `ShellScheduler`.
@MainActor
public final class ScheduledWork {
  public private(set) var isCancelled = false
  private var onCancel: (@MainActor () -> Void)?

  /// - Parameter onCancel: invoked once, the first time `cancel()` is called.
  public init(onCancel: (@MainActor () -> Void)? = nil) {
    self.onCancel = onCancel
  }

  /// Suppresses the action if it has not run yet. Idempotent.
  public func cancel() {
    guard !isCancelled else { return }
    isCancelled = true
    let handler = onCancel
    onCancel = nil
    handler?()
  }

  /// The work ran: drops the cancel handler (and what it holds) without marking it canceled.
  func finish() {
    onCancel = nil
  }

  func setCancelHandler(_ handler: @escaping @MainActor () -> Void) {
    if isCancelled {
      handler()
    } else {
      onCancel = handler
    }
  }
}

extension ScheduledWork {
  /// Runs `action` once, right after the main run loop's next Core Animation commit: an observer at order 2,000,001 on
  /// before-waiting and exit, after CA's own at 2,000,000 (as observed, not a documented guarantee; the same as
  /// `AppState.syncEngineVisibilityAfterCommit`). The commit carrying what was changed before the call goes out first.
  /// The run loop is woken after the action, so what it changed is drawn on the next pass, not after the next event.
  /// Canceling before it fires removes the observer: the action never runs.
  public static func afterCommit(_ action: @escaping @MainActor () -> Void) -> ScheduledWork {
    let work = ScheduledWork()
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities, false, 2_000_001) { _, _ in
      MainActor.assumeIsolated {
        guard !work.isCancelled else { return }
        work.finish()
        action()
        CFRunLoopWakeUp(CFRunLoopGetMain())
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    work.setCancelHandler { CFRunLoopObserverInvalidate(observer) }
    return work
  }
}

/// Runs main-actor actions after a delay. Injected into shell state objects so tests are deterministic.
@MainActor
public protocol ShellScheduler: AnyObject {
  /// Schedules `action` to run once after `delay`. Canceling the returned handle before it fires
  /// guarantees the action never runs.
  @discardableResult
  func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> ScheduledWork
}

/// Production scheduler: sleeps on an injected `Clock` inside a main-actor `Task`.
///
/// Cancellation is honored: a canceled sleep throws `CancellationError`, which returns without
/// running the action.
@MainActor
public final class ClockScheduler: ShellScheduler {
  private let clock: any Clock<Duration>

  public init(clock: any Clock<Duration> = ContinuousClock()) {
    self.clock = clock
  }

  @discardableResult
  public func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> ScheduledWork {
    let clock = self.clock
    let task = Task { @MainActor in
      do {
        try await clock.sleep(for: delay)
      } catch {
        // CancellationError: the work was canceled; do NOT run the action.
        return
      }
      // `cancel()` may land after the sleep finished but before this continuation ran.
      guard !Task.isCancelled else { return }
      action()
    }
    let work = ScheduledWork()
    work.setCancelHandler { task.cancel() }
    return work
  }
}

/// Deterministic scheduler for unit tests and previews: nothing runs until `advance(by:)`.
@MainActor
public final class ManualScheduler: ShellScheduler {
  private struct Entry {
    let sequence: Int
    let due: Duration
    let work: ScheduledWork
    let action: @MainActor () -> Void
  }

  /// Virtual time elapsed since creation.
  public private(set) var now: Duration = .zero
  private var entries: [Entry] = []
  private var nextSequence = 0

  public init() {}

  /// Number of scheduled actions that are neither canceled nor run yet.
  public var pendingCount: Int {
    entries.filter { !$0.work.isCancelled }.count
  }

  @discardableResult
  public func schedule(after delay: Duration, _ action: @escaping @MainActor () -> Void) -> ScheduledWork {
    let work = ScheduledWork()
    entries.append(Entry(sequence: nextSequence, due: now + max(delay, .zero), work: work, action: action))
    nextSequence += 1
    return work
  }

  /// Advances virtual time, running every due, non-canceled action in (due time, schedule order).
  /// Actions scheduled by running actions also run if they fall due within the window.
  public func advance(by duration: Duration) {
    let target = now + max(duration, .zero)
    while let index = nextDueIndex(upTo: target) {
      let entry = entries.remove(at: index)
      now = max(now, entry.due)
      entry.action()
    }
    now = target
    entries.removeAll { $0.work.isCancelled }
  }

  /// Runs every pending action (including ones they schedule), advancing time to the last due date.
  /// Never returns if an action always reschedules itself; use `advance(by:)` for those.
  public func runAll() {
    while let last = entries.filter({ !$0.work.isCancelled }).map(\.due).max() {
      advance(by: max(last - now, .zero))
    }
  }

  private func nextDueIndex(upTo target: Duration) -> Int? {
    var best: Int?
    for (index, entry) in entries.enumerated() where !entry.work.isCancelled && entry.due <= target {
      if let current = best {
        let other = entries[current]
        if (entry.due, entry.sequence) < (other.due, other.sequence) { best = index }
      } else {
        best = index
      }
    }
    return best
  }
}
