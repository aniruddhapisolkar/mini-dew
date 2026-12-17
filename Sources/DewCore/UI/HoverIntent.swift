import Foundation

/// Shared hover-intent timings: a quick mouseover pass leaves icons, morphs, handles, and playful glyphs still;
/// resting on a target briefly reveals them.
///
/// Waits before a motion keep their designed length (never scaled by `Motion.factor`, `Tokens.swift`).
public enum HoverIntentTiming {
  /// Short dwell before hover-only icon flips, chevron morphs, dashed-line retracts, resize handles,
  /// playful spring glyphs, Clear's strikethrough preview, Now Playing expansion, and top-bar hover reactions.
  public static let reaction: TimeInterval = 0.16

  /// Longer dwell before secondary row actions (`⋯`, unpinned pin, custom page buttons) and the rename nudge.
  public static let secondary: TimeInterval = 0.30
}

/// Gates a hover reaction behind a short dwell so quick mouseover passes stay calm while deliberate hovers
/// reveal the reaction and exits clear it immediately.
///
/// Call `setHovering(_:)` as pointer presence changes. Leaving (`false`) cancels any pending wait and clears
/// `isActive` synchronously; `reset()` silently cancels and clears without invoking `onChange` (for cell reuse or
/// hidden views); `activateNow()` completes a pending wait immediately (for fast clicks).
@MainActor
public final class HoverIntent {
  public typealias Cancel = @MainActor () -> Void
  public typealias Schedule = @MainActor (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Cancel

  public let delay: TimeInterval
  private let schedule: Schedule
  /// Raw pointer hover state as last reported.
  public private(set) var isHovered = false
  /// Whether the pointer has dwelled long enough to show the reaction.
  public private(set) var isActive = false
  /// Called whenever `isActive` flips (`true` after the dwell completes, `false` immediately on hover exit).
  public var onChange: (@MainActor (Bool) -> Void)?

  private var cancelPending: Cancel?
  private var generation = 0

  public init(delay: TimeInterval = HoverIntentTiming.reaction,
              schedule: @escaping Schedule = { HoverIntent.mainQueueSchedule($0, $1) },
              onChange: (@MainActor (Bool) -> Void)? = nil) {
    self.delay = max(0, delay)
    self.schedule = schedule
    self.onChange = onChange
  }

  /// Whether a dwell timer is currently waiting to activate (for tests).
  public var isPending: Bool { cancelPending != nil }

  /// Updates raw hover state. Returns `true` if `isActive` changed synchronously.
  @discardableResult
  public func setHovering(_ hovering: Bool) -> Bool {
    if hovering {
      guard !isHovered else { return false }
      isHovered = true
      if delay <= 0 {
        isActive = true
        onChange?(true)
        return true
      }
      generation += 1
      let wanted = generation
      cancelPending?()
      cancelPending = schedule(delay) { [weak self] in
        guard let self, self.generation == wanted, self.isHovered, !self.isActive else { return }
        self.cancelPending = nil
        self.isActive = true
        self.onChange?(true)
      }
      return false
    } else {
      isHovered = false
      generation += 1
      cancelPending?()
      cancelPending = nil
      guard isActive else { return false }
      isActive = false
      onChange?(false)
      return true
    }
  }

  /// Cancels any pending dwell and clears state silently without calling `onChange`.
  public func reset() {
    isHovered = false
    isActive = false
    generation += 1
    cancelPending?()
    cancelPending = nil
  }

  /// Immediately activates the reaction when already hovered (e.g. a fast click before the dwell completes).
  /// Returns `true` if `isActive` changed.
  @discardableResult
  public func activateNow() -> Bool {
    guard isHovered, !isActive else { return false }
    generation += 1
    cancelPending?()
    cancelPending = nil
    isActive = true
    onChange?(true)
    return true
  }

  public static func mainQueueSchedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Cancel {
    let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    return { item.cancel() }
  }
}
