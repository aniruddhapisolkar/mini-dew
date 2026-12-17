import Darwin
import Foundation
import os

/// Marks on the way from ⌘Q to the process gone, for the quit timing pass (where quit time goes:
/// window and session persistence, the flight recorder, the engine's shutdown, the process tree's exit).
///
/// Off unless `DEW_QUIT_MARKS=1` is in the environment: then each mark is a line on stderr,
/// `dew quit: <mark> <ms since process start> ms` (the same clock as `dew launch:`), and an `os_signpost` event
/// (subsystem `com.dewbrowser.macos`, category `quit`). The engine's `dew::QuitMark` writes the same line. A mark prints
/// each time it is reached (a ⌘Q held and let go before the quit, then pressed again, prints `quit.keyDown` twice): the
/// reader takes the last one before `quit.confirmed`. The first mark also prints `dew quit step: processStart <Unix ms>`,
/// so the marks line up with a clock outside the app. Off, a mark is one read of a cached bool.
public enum QuitMarks {
  /// The environment variable that turns the marks on.
  public static let variable = "DEW_QUIT_MARKS"

  /// On only for exactly `1`: unset, empty, `0` or anything else is off.
  public static func isEnabled(environment: [String: String]) -> Bool {
    environment[variable] == "1"
  }

  /// Read from the environment once.
  public static let isOn = isEnabled(environment: ProcessInfo.processInfo.environment)

  /// `dew quit: <name> <ms since process start> ms`, one decimal.
  public static func line(_ name: String, ms: Double) -> String {
    "dew quit: \(name) \(String(format: "%.1f", ms)) ms\n"
  }

  /// `dew quit step: <text>`.
  public static func stepLine(_ text: String) -> String {
    "dew quit step: \(text)\n"
  }

  private static let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "quit")
  private static let lock = NSLock()
  nonisolated(unsafe) private static var startPrinted = false

  /// The process's start (the kernel's), in Unix ms.
  private static let processStartMs: Double = {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 * 1000 }
    let start = info.kp_proc.p_un.__p_starttime
    return Double(start.tv_sec) * 1000 + Double(start.tv_usec) / 1000
  }()

  public static func mark(_ name: StaticString) {
    guard isOn else { return }
    let ms = Date().timeIntervalSince1970 * 1000 - processStartMs
    lock.lock()
    let first = !startPrinted
    startPrinted = true
    lock.unlock()
    if first { write(stepLine(String(format: "processStart %.1f", processStartMs))) }
    signposter.emitEvent(name)
    write(line("\(name)", ms: ms))
  }

  /// A `dew quit step:` line (counts, never names or addresses).
  public static func step(_ text: @autoclosure () -> String) {
    guard isOn else { return }
    write(stepLine(text()))
  }

  /// write(2), not FileHandle: also safe from an `atexit` handler.
  private static func write(_ text: String) {
    var text = text
    text.withUTF8 { _ = Darwin.write(STDERR_FILENO, $0.baseAddress, $0.count) }
  }

  nonisolated(unsafe) private static var exitWatches: [DispatchSourceProcess] = []
  nonisolated(unsafe) private static var exitHookInstalled = false

  /// At the start of the quit (marks on, once): `process.exit` from an `atexit` handler (the normal way out; the quit
  /// watchdog's `_exit` marks `quit.watchdogExit` itself), and each helper process this one started watched for its exit:
  /// `helpers.firstExit` and `helpers.allExited`, as this process sees them (helpers still running when it exits are
  /// counted in the `helpers` step line at `process.exit`).
  public static func watchQuit() {
    guard isOn else { return }
    lock.lock()
    let installed = exitHookInstalled
    exitHookInstalled = true
    lock.unlock()
    guard !installed else { return }
    let children = childProcesses()
    let total = children.count
    let exited = OSAllocatedUnfairLock(initialState: 0)
    step("helpers \(total) running at the quit's start")
    for pid in children {
      let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
      source.setEventHandler {
        let n = exited.withLock { count -> Int in count += 1; return count }
        if n == 1 { mark("helpers.firstExit") }
        if n == total { mark("helpers.allExited") }
      }
      exitWatches.append(source)
      source.resume()
    }
    helpersAtExit = { (exited.withLock { $0 }, total) }
    atexit {
      let (gone, total) = QuitMarks.helpersAtExit?() ?? (0, 0)
      QuitMarks.step("helpers \(gone) of \(total) exited before the process")
      QuitMarks.mark("process.exit")
    }
  }

  nonisolated(unsafe) private static var helpersAtExit: (() -> (Int, Int))?

  /// The processes this one started that are still running (Chromium's helpers).
  private static func childProcesses() -> [pid_t] {
    let me = getpid()
    let count = proc_listchildpids(me, nil, 0)
    guard count > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(count) * 2 + 16)
    let got = proc_listchildpids(me, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(Int(max(0, got)))).filter { $0 > 0 }
  }
}
