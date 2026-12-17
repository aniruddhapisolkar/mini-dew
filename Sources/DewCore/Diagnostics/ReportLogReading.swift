import Foundation
import Observation

/// Dew's log for a problem report: read from when the sheet
/// opens, shown as soon as it's in, and waited for by Send. Reading macOS's log store can take seconds, so Send's wait
/// ends at the first of three: the log arrives, the time runs out (the report goes with a file saying the log wasn't
/// ready), or the log row is unticked (the report goes without it).
@Observable @MainActor
public final class ReportLogReading {
  public static let fileName = "dew-log.txt"

  /// nil while it's being read; "" when there's nothing.
  public private(set) var text: String?
  /// The log as it'd be sent: nil when there's no log, the "wasn't ready" note when Send's wait ran out.
  public private(set) var file: DewReportAttachment?

  @ObservationIgnored private var reading: Task<Void, Never>?
  /// Ends the wait in progress, if any, as unticked.
  @ObservationIgnored private var stop: (() -> Void)?
  /// Send is waiting.
  public var isWaiting: Bool { stop != nil }

  public init() {}

  /// Starts reading; `read` is macOS's log store in the app, a slow fake in tests.
  public func start(_ read: @escaping @MainActor () async -> String) {
    reading = Task { @MainActor in
      let text = await read()
      self.text = text
      file = text.isEmpty ? nil : DewReportAttachment(kind: .log, name: Self.fileName, text: text)
    }
  }

  /// No log to read (no diagnostics source).
  public func none() {
    text = ""
    file = nil
  }

  /// Until the read is done, however Send's wait ended.
  public func finished() async {
    await reading?.value
  }

  public enum Wait: Equatable, Sendable {
    /// The log is in (or was already, or nothing was being read).
    case arrived
    /// `timeout` ran out first: `file` now says the log wasn't ready.
    case timedOut
    /// The log row was unticked meanwhile (`stopWaiting`).
    case stopped
  }

  /// Send's wait. Not a task group: it would wait for the read anyway (awaiting a task's value can't be canceled).
  public func wait(timeout: Duration) async -> Wait {
    guard text == nil, let reading else { return .arrived }
    let result: Wait = await withCheckedContinuation { continuation in
      let race = Race(continuation)
      stop = { race.finish(.stopped) }
      Task { @MainActor in
        await reading.value
        race.finish(.arrived)
      }
      Task { @MainActor in
        try? await Task.sleep(for: timeout)
        race.finish(.timedOut)
      }
    }
    stop = nil
    if result == .timedOut, text == nil {
      file = DewReportAttachment(kind: .log, name: Self.fileName, text: Self.notReady(after: timeout))
    }
    return result == .timedOut && text != nil ? .arrived : result
  }

  /// The log row was unticked: a wait in progress ends now. The read goes on (it shows if the row is ticked again).
  public func stopWaiting() {
    stop?()
  }

  public static func notReady(after timeout: Duration) -> String {
    "Dew's log wasn't ready: macOS was still reading it \(timeout.components.seconds) s after Send."
  }

  /// The first to finish resumes the wait; the others do nothing.
  @MainActor private final class Race {
    private var continuation: CheckedContinuation<Wait, Never>?
    init(_ continuation: CheckedContinuation<Wait, Never>) { self.continuation = continuation }
    func finish(_ value: Wait) {
      continuation?.resume(returning: value)
      continuation = nil
    }
  }
}
