import Foundation

public enum Deadline {
  /// `body`'s answer, or nil once `seconds` pass. The body runs in a task of its own that isn't waited on, so a body
  /// stuck in a blocking call (a socket, a process) can't hold the caller. `sleep`: how the time passes (tests hold it).
  public static func run<T: Sendable>(_ seconds: TimeInterval, sleep: @escaping @Sendable (TimeInterval) async -> Void = Deadline.realSleep,
                                  _ body: @escaping @Sendable () async -> T) async -> T? {
    let once = DeadlineOnce<T>()
    return await withCheckedContinuation { continuation in
      once.continuation = continuation
      let work = Task { once.resume(await body()) }
      Task {
        await sleep(seconds)
        work.cancel()
        once.resume(nil)
      }
    }
  }

  /// A real wait of `seconds` (`run`'s).
  public static let realSleep: @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }
}

final class DeadlineOnce<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  var continuation: CheckedContinuation<T?, Never>?
  func resume(_ value: T?) {
    lock.lock()
    let c = continuation
    continuation = nil
    lock.unlock()
    c?.resume(returning: value)
  }
}
