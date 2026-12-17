import Foundation
import QuartzCore

/// With `DEW_LAUNCH_MARKS=1`: time spent in a few of the sidebar's parts until the window's first layout ends, summed by
/// name, then printed as `dew.tally.<name> (<calls>×) took <ms> ms` (the launch lines: the sidebar's step was 82 to
/// 91 ms of the first layout, with nothing yet saying where). Parts nest (a row's layout holds its favicon's), so the
/// lines overlap; they say where the time is, not a sum. Off, each mark is one `Bool` check.
///
/// Here, beside `LaunchMarks`, so the list's table (TabListTable.swift) can mark its parts too; the root prints them at
/// its first layout (`RootView`).
enum LaunchTally {
  // Main thread only (`begin` gives 0 elsewhere), so these need no lock.
  nonisolated(unsafe) private static var on = LaunchMarks.printing
  nonisolated(unsafe) private static var totals: [String: (ms: Double, calls: Int)] = [:]

  /// The start of a part (0 when not tallying, or off the main thread).
  static func begin() -> CFTimeInterval { Thread.isMainThread && on ? CACurrentMediaTime() : 0 }

  static func end(_ name: String, _ start: CFTimeInterval) {
    guard Thread.isMainThread, on, start > 0 else { return }
    let ms = (CACurrentMediaTime() - start) * 1000
    let old = totals[name] ?? (0, 0)
    totals[name] = (old.ms + ms, old.calls + 1)
  }

  /// Prints the parts, busiest first, once; tallying stops.
  @MainActor static func report() {
    guard on else { return }
    on = false
    for (name, total) in totals.sorted(by: { $0.value.ms > $1.value.ms }) {
      LaunchMarks.took("dew.tally.\(name) (\(total.calls)×)", ms: total.ms)
    }
    totals = [:]
  }
}
