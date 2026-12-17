import AppKit

// The theme picker's once-a-frame save (ThemePicker.swift). Public for the app (another
// module).

// MARK: - Once a frame

/// Saves a stream of values about once a display frame: a value that comes most of a frame (¾) or more after the last
/// save is saved at once; one that comes sooner waits for the next frame, where only the newest waiting value is
/// saved. `flush` saves the waiting value now (a drag let go), `cancel` drops it (a one-off change took over).
@MainActor
public final class FrameWriteCoalescer<Value> {
  public typealias Schedule = @MainActor (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Void

  private let now: @MainActor () -> TimeInterval
  private let frameInterval: @MainActor () -> TimeInterval
  private let schedule: Schedule
  /// When the last save ran.
  private var lastWrite = -TimeInterval.infinity
  /// The frame the last save was meant for (a late timer's save still counts from its own frame), what the next
  /// scheduled save is timed from.
  private var lastSlot = -TimeInterval.infinity
  private var pending: (value: Value, write: (Value) -> Void)?
  /// Bumped when a scheduled save is no longer wanted (flushed or canceled first).
  private var generation = 0
  private var scheduled = false

  public init(now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
              frameInterval: @escaping @MainActor () -> TimeInterval = { FrameWriteCoalescer.displayFrameInterval() },
              schedule: @escaping Schedule = { FrameWriteCoalescer.mainQueueSchedule($0, $1) }) {
    self.now = now
    self.frameInterval = frameInterval
    self.schedule = schedule
  }

  /// Whether a value waits for the next frame (for the tests).
  public var isWaiting: Bool { pending != nil }

  /// Saves `value` with `write` now, or keeps it for the next frame.
  public func submit(_ value: Value, write: @escaping (Value) -> Void) {
    let time = now()
    let interval = frameInterval()
    // A little under a frame counts as a frame: moves come about once a frame, a hair early or late.
    if !scheduled, time - lastWrite >= 0.75 * interval {
      pending = nil
      lastWrite = time
      lastSlot = time
      write(value)
      return
    }
    pending = (value, write)
    if !scheduled {
      scheduled = true
      let wanted = generation
      schedule(max(0, lastSlot + interval - time)) { [weak self] in
        guard let self, self.generation == wanted else { return }
        self.scheduled = false
        // The next one is timed from the frame this one was meant for, not from when the timer got to run (it runs
        // late while the window repaints): else every wait would add the lateness and a long drag would save less
        // than once a frame. A move right after it still waits (`lastWrite` is when it ran).
        self.writePending(slot: max(self.lastSlot + interval, self.now() - interval))
      }
    }
  }

  /// Saves the waiting value now, if there is one.
  public func flush() {
    dropScheduled()
    writePending()
  }

  /// Drops the waiting value unsaved.
  public func cancel() {
    dropScheduled()
    pending = nil
  }

  private func dropScheduled() {
    generation += 1
    scheduled = false
  }

  private func writePending(slot: TimeInterval? = nil) {
    guard let pending else { return }
    self.pending = nil
    lastWrite = now()
    lastSlot = slot ?? lastWrite
    pending.write(pending.value)
  }

  /// One frame of the main screen (the key window's), 1/60 s when there's none.
  public static func displayFrameInterval() -> TimeInterval {
    1 / Double(max(1, NSScreen.main?.maximumFramesPerSecond ?? 60))
  }

  public static func mainQueueSchedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
  }
}
