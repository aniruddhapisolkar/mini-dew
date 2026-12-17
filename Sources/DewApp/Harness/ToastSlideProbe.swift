#if DEW_E2E
import AppKit
import QuartzCore

/// E2E (`motion-length/toast*`): the toast stack coming up from below the window, its progress on screen (0 below the
/// window, 1 in place, past 1 with the bounce), read from the render server's presentation once a frame. Runs only
/// while the log is armed, for the length of the stack's motion.
@MainActor
final class ToastSlideProbe: NSObject {
  static let log = MotionProbeLog()
  private static var running: ToastSlideProbe?
  private weak var view: NSView?
  private let from: CGFloat, to: CGFloat, until: CFTimeInterval
  private var link: CADisplayLink?

  private init(view: NSView, from: CGFloat, to: CGFloat, until: CFTimeInterval) {
    self.view = view
    self.from = from
    self.to = to
    self.until = until
    super.init()
  }

  /// Follows `view`'s top (its frame's minY in its superview, `from` → `to`) for `duration` s, if the log is armed.
  static func follow(_ view: NSView, from: CGFloat, to: CGFloat, for duration: CFTimeInterval) {
    guard log.armed, abs(to - from) > 0.5 else { return }
    running?.stop()
    let probe = ToastSlideProbe(view: view, from: from, to: to, until: CACurrentMediaTime() + duration)
    running = probe
    log.note(0)
    let link = view.displayLink(target: probe, selector: #selector(tick(_:)))
    link.add(to: .main, forMode: .common)
    probe.link = link
  }

  @objc private func tick(_ link: CADisplayLink) {
    guard let layer = view?.layer, CACurrentMediaTime() < until else { return stop() }
    let shown = layer.presentation() ?? layer
    // The layer's position is its anchor's: back to the frame's top (the same height at both ends).
    let top = shown.position.y - layer.anchorPoint.y * shown.bounds.height
    Self.log.note(Double((top - from) / (to - from)))
  }

  private func stop() {
    link?.invalidate()
    link = nil
    if Self.running === self { Self.running = nil }
  }
}
#endif
