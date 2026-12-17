import AppKit
import os

/// Where a workspace switch spends the main thread, measured before any work is staged behind a swipe chain. Each part
/// of a switch is timed in place, counted, and marked as an os_signpost interval
/// (subsystem com.dewbrowser.macos, category "switch") so a trace lines up with the numbers. Read by the swipe-chain perf
/// E2E; cheap enough to stay on (two clock reads per part).
@MainActor
enum SwitchCost {
  struct Stat {
    var count = 0
    var ms = 0.0
    var max = 0.0
  }

  nonisolated static let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "switch")
  private(set) static var stats: [String: Stat] = [:]

  /// The parts added during each switch's turn still open (`untilEndOfTurn`), by the switch.
  private static var turnParts: [Int: [String: Stat]] = [:]
  private static var nextTurn = 0
  /// The last switch turn's "turn.parts" line (the perf harness logs it).
  private(set) static var lastTurnLine: String?

  static func add(_ name: String, ms: Double) {
    var stat = stats[name] ?? Stat()
    stat.count += 1
    stat.ms += ms
    stat.max = Swift.max(stat.max, ms)
    stats[name] = stat
    for turn in turnParts.keys {
      var part = turnParts[turn]?[name] ?? Stat()
      part.count += 1
      part.ms += ms
      part.max = Swift.max(part.max, ms)
      turnParts[turn]?[name] = part
    }
  }

  static func count(_ name: String) { add(name, ms: 0) }

  /// A switch's turn is open (`untilEndOfTurn`): the window's own layout and display passes are timed as parts then.
  /// It stays open until the run loop next sleeps, so on a busy run loop that doesn't sleep, passes after the switch's
  /// own count towards its turn.parts too.
  static var isTurnOpen: Bool { !turnParts.isEmpty }

  @discardableResult
  static func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
    let state = signposter.beginInterval("part", id: signposter.makeSignpostID(), "\(name, privacy: .public)")
    let t0 = CACurrentMediaTime()
    defer {
      add(name, ms: (CACurrentMediaTime() - t0) * 1000)
      signposter.endInterval("part", state)
    }
    return try body()
  }

  /// A part timed across early returns: `let timing = SwitchCost.start("x"); defer { timing.finish() }`.
  struct Timing {
    let name: String
    let t0: CFTimeInterval
    let state: OSSignpostIntervalState
    @MainActor func finish() {
      SwitchCost.add(name, ms: (CACurrentMediaTime() - t0) * 1000)
      SwitchCost.signposter.endInterval("part", state)
    }
  }

  static func start(_ name: String) -> Timing {
    Timing(name: name, t0: CACurrentMediaTime(),
           state: signposter.beginInterval("part", id: signposter.makeSignpostID(), "\(name, privacy: .public)"))
  }

  /// The rest of this run-loop turn, from now: what the switch set off on the main thread before it next sleeps
  /// (layout, display, the Core Animation commit and its observers), as `name`. At its end one "turn.parts" event (`log
  /// stream --signpost`, this subsystem and category) splits it, with no tool attached: `call`, from the switch to the
  /// first run-loop observer after it (the switch itself); `observers`, from there to the turn's end (AppKit's layout
  /// and display, the Core Animation commit); then every part timed during the turn (`layout.rows`, `layout.column`,
  /// `layout.root`, `sidebar.update`, `pane.show`, …) as total ms / count. Parts nest (`refresh.apply` holds
  /// `engine.syncVisibility`), so they don't add up to the total.
  static func untilEndOfTurn(_ name: String) {
    let t0 = CACurrentMediaTime()
    let state = signposter.beginInterval("turn", id: signposter.makeSignpostID(), "\(name, privacy: .public)")
    nextTurn += 1
    let turn = nextTurn
    turnParts[turn] = [:]
    final class Marks: @unchecked Sendable { var firstObserver: CFTimeInterval? }
    let marks = Marks()
    // Runs once, the first observer of any kind after the call: the switch itself (its events) ends there, and the rest
    // of the turn (AppKit's layout and display, the Core Animation commit, all run from run-loop observers) starts.
    let first = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, false, CFIndex.min + 1) { _, _ in
      if marks.firstObserver == nil { marks.firstObserver = CACurrentMediaTime() }
    }
    if let first { CFRunLoopAddObserver(CFRunLoopGetMain(), first, .commonModes) }
    // After the Core Animation commit (2,000,000) and the after-commit engine sync (2,000,001).
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 3_000_000) { _, _ in
      MainActor.assumeIsolated {
        let end = CACurrentMediaTime()
        add(name, ms: (end - t0) * 1000)
        signposter.endInterval("turn", state)
        if let first { CFRunLoopObserverInvalidate(first) }
        let split = marks.firstObserver ?? end
        var line = String(format: "%@ %.1f call %.1f observers %.1f", name, (end - t0) * 1000, (split - t0) * 1000,
                          (end - split) * 1000)
        for (part, stat) in (turnParts[turn] ?? [:]).sorted(by: { $0.value.ms > $1.value.ms }) where part != name {
          line += String(format: " | %@ %.1f/%d", part, stat.ms, stat.count)
        }
        turnParts[turn] = nil
        lastTurnLine = line
        signposter.emitEvent("turn.parts", "\(line, privacy: .public)")
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  static func reset() { stats = [:] }
}
