import Foundation

/// One document's temporary layout fit. Measurements and zoom writes are supplied by the browser so a
/// reply can be rejected after a new document, resize, or user zoom without touching the new page.
@MainActor
public final class PageWidthFit {
  public struct Measurement {
    public let viewport: Int
    let cssViewport: Int
    public let content: Int
    public let deviceScale: Double
    let actualSizeChangesWidthQuery: Bool

    public init(viewport: Int, content: Int, deviceScale: Double, cssViewport: Int? = nil,
                actualSizeChangesWidthQuery: Bool = false) {
      self.viewport = viewport
      self.cssViewport = cssViewport ?? viewport
      self.content = content
      self.deviceScale = deviceScale
      self.actualSizeChangesWidthQuery = actualSizeChangesWidthQuery
    }

    var overflows: Bool { content > viewport }

    var fitFactor: Double? {
      guard viewport > 0, content > viewport, deviceScale.isFinite, deviceScale > 0 else { return nil }
      let overflow = content - viewport
      guard overflow <= 48, Double(overflow) <= Double(viewport) * 0.05 else { return nil }
      return max(PageWidthFit.minimumFactor, Double(viewport) / Double(content))
    }
  }

  public enum Availability: Equatable {
    case hidden, suspended, ready
  }

  public enum Reading {
    case measured(Measurement), locked, timedOut, unavailable
  }

  public typealias WidthQueryCheck = (previousFitted: Int, actualSize: Int)
  public typealias Measure = (Double?, (width: Double, height: Double), WidthQueryCheck?, Bool, (@MainActor (Reading) -> Void)?) -> Void
  private nonisolated static let minimumFactor = 0.95
  private static let settle: Duration = .milliseconds(160)

  private let scheduler: any ShellScheduler
  private let now: () -> Duration
  private let dragging: () -> Bool
  private let screenScale: () -> Double?
  private let measure: Measure
  private let stopObservingLayout: () -> Void
  private let resizeWaitChanged: (Bool) -> Void
  private let apply: (Double) -> Bool
  private let changed: () -> Void

  private var automatic = false
  private var requested = false
  private var optedOut = false
  private var availability = Availability.hidden
  private var viewport = (width: 0, height: 0)
  private var generation = 0
  private var usedLateReply = false
  private var settleAt: Duration = .zero
  private var waiting: ScheduledWork?
  private var waitingForInputEnd = false {
    didSet {
      if waitingForInputEnd != oldValue { resizeWaitChanged(waitingForInputEnd) }
    }
  }
  private var applied = 1.0
  private var verifiedFit: (paneWidth: Int, clientWidth: Int, cssWidth: Int)?
  private var baseScale: Double?
  /// Published only after a renderer reading confirms the page fits.
  public private(set) var fittedFactor: Double?

  /// `screenScale` is the window's current backing scale: a window moved to another display changes the
  /// renderer's device scale, and a stale expectation would reject every later reading.
  public init(scheduler: any ShellScheduler = ClockScheduler(), dragging: @escaping () -> Bool,
              now: @escaping () -> Duration = { .seconds(ProcessInfo.processInfo.systemUptime) },
              screenScale: @escaping () -> Double? = { nil },
              measure: @escaping Measure, stopObservingLayout: @escaping () -> Void,
              resizeWaitChanged: @escaping (Bool) -> Void = { _ in },
              apply: @escaping (Double) -> Bool, changed: @escaping () -> Void) {
    self.scheduler = scheduler
    self.now = now
    self.dragging = dragging
    self.screenScale = screenScale
    self.measure = measure
    self.stopObservingLayout = stopObservingLayout
    self.resizeWaitChanged = resizeWaitChanged
    self.apply = apply
    self.changed = changed
  }

  /// Actual Size opts this document out of automatic fitting only; Fit Page Width can still ask for it.
  public var canRequest: Bool { availability == .ready && viewport.width > 0 }
  private var canCheck: Bool { canRequest && (requested || (automatic && !optedOut)) }

  public func setAutomatic(_ enabled: Bool) {
    guard enabled != automatic else { return }
    automatic = enabled
    if !enabled {
      requested = false
      clear()
    }
    restart()
  }

  public func setAvailability(_ value: Availability) {
    guard value != availability else { return }
    availability = value
    if value == .suspended { clear() }
    restart()
  }

  public func viewportChanged(width: Int, height: Int) {
    guard viewport != (width, height) else { return }
    viewport = (width, height)
    if canCheck { restart() }
  }

  public func resizeInputEnded() {
    guard waitingForInputEnd, !dragging() else { return }
    restart()
  }

  public func request() {
    guard canRequest, fittedFactor == nil else { return }
    requested = true
    restart()
  }

  public func documentChanged() {
    optedOut = false
    requested = false
    clear()
    restart(resetObservation: true)
  }

  /// Chromium has already released its temporary level. Do not re-enter it while it is changing zoom.
  public func engineEnded(manualZoom: Bool) {
    applied = 1
    if manualZoom { cancelForManualZoom() } else { documentChanged() }
  }

  /// True when returning to actual size only needs to remove Dew's temporary fit.
  @discardableResult
  public func cancelForManualZoom() -> Bool {
    let hadFit = applied < 1 || fittedFactor != nil
    optedOut = true
    requested = false
    clear()
    restart()
    return hadFit
  }

  /// A renderer notification only schedules a decision. The next read still has to match the current pane and zoom.
  public func layoutChanged() {
    if canCheck { restart() }
  }

  private func restart(resetObservation: Bool = false) {
    if !resetObservation && canCheck && waitingForInputEnd && dragging() { return }
    generation += 1
    usedLateReply = false
    waitingForInputEnd = false
    if resetObservation || !canCheck { stopObservingLayout() }
    guard canCheck, readyForReading else {
      waiting?.cancel()
      waiting = nil
      return
    }
    settleAt = now() + Self.settle
    if waiting == nil { scheduleSettledReading(after: Self.settle) }
  }

  private func scheduleSettledReading(after delay: Duration) {
    waiting = scheduler.schedule(after: delay) { [weak self] in
      guard let self else { return }
      self.waiting = nil
      guard self.canCheck, self.readyForReading else { return }
      let remaining = self.settleAt - self.now()
      if remaining > .zero {
        self.scheduleSettledReading(after: remaining)
        return
      }
      let queryCheck: WidthQueryCheck? = self.verifiedFit.flatMap { previous in
        guard self.applied < 1, self.viewport.width < previous.paneWidth else { return nil }
        return (previous.cssWidth, self.viewport.width)
      }
      self.read(checkWidthQueries: queryCheck) { fit, reading in
        if case .measured(let measurement) = reading { fit.consider(measurement) }
      }
    }
  }

  private var readyForReading: Bool {
    guard dragging() else { return true }
    waitingForInputEnd = true
    return false
  }

  private func isCurrent(_ ticket: Int) -> Bool { generation == ticket && canCheck }

  private func read(checkWidthQueries: WidthQueryCheck? = nil, then consume: ((PageWidthFit, Reading) -> Void)? = nil) {
    let ticket = generation
    let expected = (screenScale() ?? baseScale).map { $0 * applied }
    let size = (width: Double(viewport.width) / applied, height: Double(viewport.height) / applied)
    guard let consume else {
      measure(expected, size, nil, applied < 1, nil)
      return
    }
    var finished = false
    measure(expected, size, checkWidthQueries, applied < 1) { [weak self] reading in
      guard let self, !finished, self.isCurrent(ticket), self.readyForReading else { return }
      if case .timedOut = reading {
        // One outstanding query per decision may use the extra second. A late result resumes
        // that same decision, without resampling or rolling back the zoom it was measuring.
        if !self.usedLateReply {
          self.usedLateReply = true
        } else {
          finished = true
          consume(self, .unavailable)
        }
        return
      }
      finished = true
      consume(self, reading)
    }
  }

  private func consider(_ reading: Measurement) {
    if applied < 1, reading.actualSizeChangesWidthQuery {
      checkActualSize(from: reading)
      return
    }
    let width = Int((Double(reading.viewport) * applied).rounded())
    guard reading.overflows else {
      // A clean root reports the viewport width even if its content is narrower. On widening, use
      // the previous verified CSS viewport as a zoom target, then verify it against the new layout.
      if let verifiedFit, viewport.width > verifiedFit.paneWidth {
        let target = min(1, Double(width) / Double(verifiedFit.clientWidth))
        if target > applied + 0.0001 {
          attempt(target, fallback: applied)
          return
        }
      }
      confirm(reading)
      return
    }

    let actual = Measurement(viewport: width, content: reading.content, deviceScale: baseScale ?? reading.deviceScale)
    guard let factor = actual.fitFactor else { rollback(); return }
    baseScale = actual.deviceScale
    attempt(factor, fallback: Self.minimumFactor)
  }

  /// The fitted layout can hide a breakpoint that drops the overflow entirely at Actual Size.
  /// On an inconclusive read, restore the zoom we held on the new pane before the trial.
  private func checkActualSize(from fitted: Measurement) {
    let previous = applied
    verifiedFit?.paneWidth = viewport.width
    guard apply(1) else {
      if !fitted.overflows { confirm(fitted) }
      return
    }
    applied = 1
    read { fit, reading in
      if case .measured(let actual) = reading {
        fit.consider(actual)
      } else if fit.apply(previous) {
        fit.applied = previous
        if !fitted.overflows { fit.confirm(fitted) }
        fit.read()
      } else {
        fit.clear()
      }
    }
  }

  private func attempt(_ factor: Double, fallback: Double) {
    guard apply(factor) else { rollback(); return }
    applied = factor
    read { fit, reading in
      switch reading {
      case .measured(let measurement) where !measurement.overflows:
        fit.confirm(measurement)
      case .measured where factor > fallback:
        fit.attempt(fallback, fallback: fallback)
      case .measured:
        fit.rollback()
      case .locked:
        break // The observer rechecks when the scroll lock clears.
      case .unavailable, .timedOut:
        // A temporary renderer failure must not leave an unverified zoom in place.
        if let previous = fit.fittedFactor, fit.apply(previous) {
          fit.applied = previous
          fit.read()
        } else {
          fit.rollback()
        }
      }
    }
  }

  private func confirm(_ reading: Measurement) {
    guard applied < 1 else { clear(); return }
    verifiedFit = (viewport.width, reading.viewport, reading.cssViewport)
    publish(applied)
  }

  private func rollback() {
    let needsBaseline = applied < 1
    clear()
    if needsBaseline { read() }  // Retake the observer's baseline and leave the next decision to a layout change.
  }

  private func clear() {
    if applied < 1 { _ = apply(1) }
    applied = 1
    baseScale = nil
    verifiedFit = nil
    publish(nil)
  }

  private func publish(_ factor: Double?) {
    guard fittedFactor != factor else { return }
    fittedFactor = factor
    changed()
  }
}
