#if DEW_E2E
import Foundation
import QuartzCore

/// E2E (`motion-length/*`): a value per frame of a motion, kept while `armed`, from any thread. The toasts feed it
/// through `ToastSlideProbe`.
final class MotionProbeLog: @unchecked Sendable {
  private let lock = NSLock()
  private var isArmed = false
  private var kept: [(t: CFTimeInterval, value: Double)] = []

  var armed: Bool {
    get { lock.withLock { isArmed } }
    set { lock.withLock { isArmed = newValue } }
  }

  var samples: [(t: CFTimeInterval, value: Double)] {
    get { lock.withLock { kept } }
    set { lock.withLock { kept = newValue } }
  }

  func note(_ value: Double) {
    lock.withLock {
      guard isArmed else { return }
      let now = CACurrentMediaTime()
      // One sample per frame: the setter and the body of the same frame give the same value.
      if let last = kept.last, now - last.t < 0.004, last.value == value { return }
      kept.append((now, value))
    }
  }
}
#endif
