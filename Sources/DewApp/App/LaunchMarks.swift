import AppKit
import Darwin
import DewCore
import DewEngine
import Foundation
import QuartzCore
import os

/// Marks on the way from process start to the first window, for explaining launch timing (unscored runs).
///
/// Off unless `DEW_LAUNCH_MARKS=1` is in the environment: then each mark is a line on stderr,
/// `dew launch: <mark> <ms since process start> ms` (`LaunchMarkLines`), and an `os_signpost` event (subsystem
/// `com.dewbrowser.macos`, category `launch`) for Instruments. Each mark is taken once per process. Off, a mark is one read
/// of a bool cached at the first mark: no clock read, no string, no lock.
enum LaunchMarks {
  /// Read from the environment once.
  static let isOn = LaunchMarkLines.isOn(environment: ProcessInfo.processInfo.environment)

  private static let signposter = OSSignposter(subsystem: "com.dewbrowser.macos", category: "launch")
  nonisolated(unsafe) private static var taken = Set<String>()
  private static let lock = NSLock()

  /// The process's start (the kernel's), in the wall clock.
  private static let processStart: Date = {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
    let start = info.kp_proc.p_un.__p_starttime
    return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
  }()

  /// Milliseconds since the process started.
  static var sinceStart: Double { Date().timeIntervalSince(processStart) * 1000 }

  static func mark(_ name: StaticString) {
    guard isOn else { return }
    let key = "\(name)"
    lock.lock()
    let first = taken.insert(key).inserted
    lock.unlock()
    guard first else { return }
    signposter.emitEvent(name)
    write(LaunchMarkLines.mark(key, ms: sinceStart))
  }

  /// Whether marks print (`DEW_LAUNCH_MARKS=1`): a caller can time finer steps then (the app's root and sidebar).
  static var printing: Bool { isOn }

  /// A step's own length (only while printing): `dew launch: <name> took <ms> ms`.
  static func took(_ name: String, ms: Double) {
    guard isOn else { return }
    write("dew launch: \(name) took \(String(format: "%.1f", ms)) ms\n")
  }

  /// `mark` for a caller on the main thread that runs again and again after launch (a sidebar cell's configure): after
  /// its first call it costs one Bool, not a lock and a string.
  @MainActor static func markOnce(_ name: StaticString, _ done: inout Bool) {
    guard !done else { return }
    done = true
    mark(name)
  }

  /// Set at the first root layout (main thread, as every layout): later layouts skip both root marks without a lock.
  nonisolated(unsafe) static var rootDone = false

  /// The first root layout of any window (one restored before the first window shows can take it), and the next
  /// main-queue turn after it (not a commit point: the main queue can be served before the turn's Core Animation commit;
  /// `window.firstCommitDone` is the commit).
  static func rootLaidOut() {
    guard isOn, !rootDone else { return }
    rootDone = true
    // The root printed its launch tally (`LaunchTally`) just before.
    mark("root.firstLayout")
    DispatchQueue.main.async {
      LaunchMarks.mark("root.firstTurnDone")
      MainActor.assumeIsolated { LaunchMarks.stepTotals("atFirstTurnDone") }
    }
  }

  /// One `dew launch step:` line with the root views' layout passes so far (every window's, restored ones too) and the engine's main-thread pump time and
  /// request contexts since the process started.
  @MainActor static func stepTotals(_ label: String) {
    guard isOn else { return }
    let e = DewEngineBootstrap.launchStats()
    func n(_ k: String) -> Double { (e[k] as? NSNumber)?.doubleValue ?? -1 }
    write(LaunchMarkLines.totals(label, atMs: sinceStart, rootLayouts: SidebarCellCounters.rootLayouts,
                                 rootLayoutMs: SidebarCellCounters.rootLayoutMs, pumpTurns: n("pumpTurns"), pumpMs: n("pumpMs"),
                                 pumpMaxMs: n("pumpMaxMs"), contexts: n("contexts"), contextsMs: n("contextsMs")))
  }

  private static func write(_ line: String) {
    FileHandle.standardError.write(Data(line.utf8))
  }

  nonisolated(unsafe) private static var showWatched = false
  nonisolated(unsafe) private static var occlusionObserver: NSObjectProtocol?
  nonisolated(unsafe) private static var vsync: FirstVsync?

  /// The first window's first show: totals before it, then when the show turn's Core Animation commit is done
  /// (`window.firstCommitDone`), the first display refresh after it (`window.firstVsync`) and when macOS first calls it
  /// visible (`window.occlusionVisible`). Off: nothing. Taken from `showAndRestoreFullScreen`; timing runs aren't first
  /// launches.
  @MainActor static func beforeFirstShow(_ window: NSWindow) {
    guard isOn, !showWatched else { return }
    showWatched = true
    stepTotals("beforeShow")
    // Once, at this turn's end (the run loop about to wait, or a run of it ending), right after Core Animation's commit
    // observer (order 2000000, on the same two activities) has committed the show. (A transaction's completion block would
    // wait for the animations added in it too.)
    let ends = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    let committed = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, ends, false, 2_000_001) { _, _ in
      LaunchMarks.mark("window.firstCommitDone")
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), committed, .commonModes)
    if window.occlusionState.contains(.visible) {
      LaunchMarks.mark("window.earlyOcclusionVisible")
      LaunchMarks.stepTotals("atVisible")
    } else {
      occlusionObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                                 object: window, queue: .main) { [weak window] _ in
        MainActor.assumeIsolated {
          guard let window, window.occlusionState.contains(.visible) else { return }
          LaunchMarks.mark("window.occlusionVisible")
          LaunchMarks.stepTotals("atVisible")
          if let o = LaunchMarks.occlusionObserver { NotificationCenter.default.removeObserver(o) }
          LaunchMarks.occlusionObserver = nil
        }
      }
    }
    let tick = FirstVsync()
    vsync = tick
    tick.link = window.displayLink(target: tick, selector: #selector(FirstVsync.fired(_:)))
    tick.link?.add(to: .main, forMode: .common)
  }

  /// The first display refresh after the first show (one callback, then the link is gone).
  @MainActor final class FirstVsync: NSObject {
    var link: CADisplayLink?
    @objc func fired(_ link: CADisplayLink) {
      LaunchMarks.mark("window.firstVsync")
      link.invalidate()
      self.link = nil
      LaunchMarks.vsync = nil
    }
  }
}
