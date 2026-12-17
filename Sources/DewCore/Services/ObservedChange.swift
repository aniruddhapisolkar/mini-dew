import Foundation
import Observation

/// Waits for what a read gives to be able to change, so a follow loop wakes on the change rather than on a timer that
/// compares and goes back to sleep.
@MainActor
public enum ObservedChange {
  /// A notification that can change the read's answer without any `@Observable` state changing (AppKit's window and
  /// app state: miniaturized, hidden, on another Space).
  public struct Note: @unchecked Sendable {
    public let center: NotificationCenter
    public let name: Notification.Name
    public init(_ name: Notification.Name, in center: NotificationCenter = .default) {
      self.center = center
      self.name = name
    }
  }

  /// Returns once `read` may answer differently: an `@Observable` property it reads is set, one of `notes` is posted, or
  /// `fallback` passes (for what it reads that neither reaches), whichever comes first; at once when the task is
  /// canceled. The caller reads again after: a change to a property can come back to the same answer.
  public static func next(of read: () -> Void, notes: [Note] = [], fallback: Duration? = nil) async {
    let once = ObservedChangeOnce()
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        once.arm(continuation)
        withObservationTracking(read) { once.resume() }
        for note in notes {
          once.keep(note.center.addObserver(forName: note.name, object: nil, queue: nil) { _ in once.resume() }, in: note.center)
        }
        if let fallback {
          once.keep(Task { try? await Task.sleep(for: fallback); once.resume() })
        }
      }
    } onCancel: {
      once.resume()
    }
  }
}

/// The one resume of `ObservedChange.next`, from whichever comes first (on any thread), and the end of the others.
final class ObservedChangeOnce: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Never>?
  private var done = false
  private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
  private var timer: Task<Void, Never>?

  /// A resume that came first (a cancel before the wait began) resumes it at once.
  func arm(_ continuation: CheckedContinuation<Void, Never>) {
    let late = lock.withLock { () -> Bool in
      if done { return true }
      self.continuation = continuation
      return false
    }
    if late { continuation.resume() }
  }

  func keep(_ observer: any NSObjectProtocol, in center: NotificationCenter) {
    let late = lock.withLock { () -> Bool in
      if done { return true }
      observers.append((center, observer))
      return false
    }
    if late { center.removeObserver(observer) }
  }

  func keep(_ task: Task<Void, Never>) {
    let late = lock.withLock { () -> Bool in
      if done { return true }
      timer = task
      return false
    }
    if late { task.cancel() }
  }

  func resume() {
    let (continuation, observers, timer) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, [(NotificationCenter, any NSObjectProtocol)], Task<Void, Never>?) in
      guard !done else { return (nil, [], nil) }
      done = true
      defer { self.continuation = nil; self.observers = []; self.timer = nil }
      return (self.continuation, self.observers, self.timer)
    }
    for (center, observer) in observers { center.removeObserver(observer) }
    timer?.cancel()
    continuation?.resume()
  }
}
