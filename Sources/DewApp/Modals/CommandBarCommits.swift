import AppKit
#if canImport(Darwin)
import Darwin
#endif
import DewCore
import QuartzCore

/// What Core Animation's commits hold once the main window's command bar opens (⌘T).
///
/// - Under E2E (`--e2e`, not a perf run's `--e2e-frames=off`: `UIAnchors.underE2E`) or with `DEW_COUNTS=1` (`records`):
/// the first commit after an opening is kept (`firstCommit`): the bar shown and laid out, the main card showing the
/// pane's page as the app has it (with its New Page: the backdrop, or in incognito the incognito New Page), and nothing
/// left for the root's or the sidebar's next pass. Off, nothing is installed or timed, and the E2E check says it can't
/// tell (`KeyboardTypingSuites`). ⌘T must ship in one commit (`KeyboardTypingSuites`' ⌘T rounds check it,
/// `commandBarFirstCommit(session:)`). - With `DEW_COUNTS=1`: for 400 ms after the opening, one stderr line per commit
/// (the run loop's `beforeWaiting` or `exit`, right after CA's own observer): `dew.cmdbar.commit +<ms since the key>
/// act=<bw|exit> bar=<shown 0/1> barLaidOut=<0/1> typed=<-|0|1> page=<live|old> newPage=<0/1> incognitoNewPage=<0/1>
/// rootNeedsLayout=<0/1> rowsPending=<0/1> needsDisplay=<0/1> wallpaper=<0/1> queue=<n> wallMs=<since the last line>
/// cpuMs=<main thread CPU since the last line> caughtUp=<ms|-> parts=<the catch-up's steps, ms>`. `typed`: a key was
/// typed into the bar before this commit (`-`: none), and whether the bar was laid out when the first one came (1). A
/// bar-only commit followed by a page commit (`page=old` or `rootNeedsLayout=1`, then `page=live` with a large
/// `wallMs`) is cause A; both in the first, then a commit with `wallpaper` changed and `queue>0`, cause B.
///
/// The key is the opening's event when one is being handled (⌘T's key-down), else the moment it opened (a click).
///
/// Keys typed after ⌘T can all be handled before that first commit: events already queued behind ⌘T (a fast typist, the
/// E2E's queued rounds) are taken from the queue one after another with no run-loop pass between them, and the pass
/// that finally exits commits at its `exit`, before AppKit's layout pass (which runs at `beforeWaiting`). Each letter
/// changes the bar's text and results and marks it for layout, so that commit holds the bar as the opening laid it out,
/// with the letters' layout still to come. The record notes that keys were typed before the commit
/// (`laidOutBeforeTyping`, `barTyped`), but nothing says which mark on the bar is whose, so such a commit with the bar
/// left for layout is `typedOverBar`: not judged (the E2E logs it), never counted as whole. The opening is whole only
/// when the bar was laid out at the commit.
/// What shows the main window's command bar: the modal layer (`ModalLayer`), or a New Page's own search
/// (`NewPageSearchHost`): its bar is shown, and laid out.
@MainActor
protocol CommandBarCommitHost: NSView {
  var commandBarCommitState: (bar: Bool, barLaidOut: Bool) { get }
}

extension ModalLayer: CommandBarCommitHost {}

@MainActor
enum CommandBarCommits {
  struct FirstCommit {
    let session: UUID
    /// Since the key (or the opening), ms.
    let ms: Double
    let activity: String
    let bar: Bool
    let barLaidOut: Bool
    let pageLive: Bool
    /// New Page's backdrop (`NewPage`) shown.
    let newPage: Bool
    /// The incognito New Page (`IncognitoNewPage`) shown.
    let incognitoNewPage: Bool
    /// The window was incognito (its New Page is the incognito one, with no backdrop).
    let incognito: Bool
    let rootNeedsLayout: Bool
    let rowsPending: Bool
    /// The key's handler brought the whole window up to date (`RootView.catchUpForCommandBar`), and in how long.
    let caughtUpMs: Double?
    /// The catch-up's steps and what each took (`RootView.catchUpForCommandBar`), for the summary.
    let caughtUpParts: String?
    /// A key reached the bar's field before this commit, and whether the bar was laid out then (nil: none typed).
    let laidOutBeforeTyping: Bool?

    /// The bar and the page it opened with went out together, laid out, with no pass of the window left behind.
    var isWhole: Bool { bar && barLaidOut && pageLive && !rootNeedsLayout && !rowsPending }

    /// It can't tell whether the bar's own layout was done: keys typed after ⌘T reached the bar before this commit and the
    /// bar was left for layout, with everything else whole. Their edits (text, results) mark the bar too, and nothing
    /// says which mark is whose, so that commit is neither a pass nor a failure (a snapshot taken at the first key
    /// can't excuse a later mark). The rounds whose typing comes after the commit are judged.
    var typedOverBar: Bool {
      laidOutBeforeTyping != nil && bar && !barLaidOut && pageLive && !rootNeedsLayout && !rowsPending
    }

    /// The New Page this window shows went out with it: the backdrop in a regular window, the incognito New Page (and no
    /// backdrop) in an incognito one.
    var showsItsNewPage: Bool { incognito ? incognitoNewPage && !newPage : newPage && !incognitoNewPage }

    var summary: String {
      "+\(Int(ms.rounded())) ms act=\(activity) bar=\(bar) barLaidOut=\(barLaidOut) pageLive=\(pageLive) newPage=\(newPage)"
        + " incognitoNewPage=\(incognitoNewPage) incognito=\(incognito)"
        + " rootNeedsLayout=\(rootNeedsLayout) rowsPending=\(rowsPending) caughtUp=\(caughtUpMs.map { String(format: "%.1f ms", $0) } ?? "no")"
        + " typedBeforeCommit=\(laidOutBeforeTyping.map { $0 ? "after the bar was laid out" : "before the bar was laid out" } ?? "no")"
        + (caughtUpParts.map { " (\($0))" } ?? "")
    }
  }

  /// Openings are recorded: under E2E but not a perf run (`UIAnchors.underE2E`: `--e2e-frames=off` turns it off, so perf
  /// runs pay no observer), or with `DEW_COUNTS=1`. Read once.
  /// `DEW_CMDBAR_COMMITS=1`: only these commit lines, without `DEW_COUNTS`' per-class counters (which cost ~0.9 s
  /// per ⌘T on a big profile, Measure 4-3), so the lines time the opening itself.
  static let linesOnly = ProcessInfo.processInfo.environment["DEW_CMDBAR_COMMITS"] == "1"
  static let records = ViewCounts.isOn || linesOnly || UIAnchors.underE2E

  /// The last opening's first commit (only while `records`).
  private(set) static var firstCommit: FirstCommit?

  private static var session: UUID?
  private static weak var layer: (any CommandBarCommitHost)?
  private static var keyTime: TimeInterval = 0
  private static var caughtUpMs: Double?
  private static var caughtUpParts: String?
  /// Whether the bar was laid out when the first key reached its field, before the first commit (nil: none yet).
  private static var laidOutBeforeTyping: Bool?
  private static var observer: CFRunLoopObserver?
  private static var logs = false
  private static var lastWall: TimeInterval = 0
  private static var lastCPU: UInt64 = 0

  /// The main window's command bar was shown for `session` (`ModalLayer.sync`, or a New Page's own search).
  static func opened(session: UUID, layer: any CommandBarCommitHost) {
    guard records else { return }
    stop()
    let now = ProcessInfo.processInfo.systemUptime
    let event = NSApp.currentEvent
    keyTime = event.flatMap { $0.type == .keyDown && now - $0.timestamp < 2 ? $0.timestamp : nil } ?? now
    self.session = session
    self.layer = layer
    caughtUpMs = nil
    caughtUpParts = nil
    laidOutBeforeTyping = nil
    logs = ViewCounts.isOn || linesOnly
    lastWall = keyTime
    lastCPU = mainThreadCPU()
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    // Right after CA's commit observer (order 2,000,000), as `KeyboardMonitor.noteCommitPoint`.
    let made = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_001) { _, activity in
      MainActor.assumeIsolated { committed(activity) }
    }
    observer = made
    CFRunLoopAddObserver(CFRunLoopGetMain(), made, .commonModes)
  }

  /// The key's handler brought the window up to date for the opening (`RootView.catchUpForCommandBar`).
  static func caughtUp(ms: Double, parts: String) {
    guard session != nil else { return }
    caughtUpMs = ms
    caughtUpParts = parts
  }

  /// A key is about to change the command bar's text (`NavigableField.controlTextDidChange`, the bar's field only).
  /// The first one before the opening's first commit notes whether the bar was laid out then: what that key and the ones
  /// after it mark for layout is the typing's own update. Nothing while not recording (`session` is nil then).
  static func barTyped() {
    guard let session, laidOutBeforeTyping == nil, firstCommit?.session != session, let layer else { return }
    laidOutBeforeTyping = layer.commandBarCommitState.barLaidOut
  }

  /// The calling thread's CPU time, ns: the main thread's (main actor only, from `opened` and the commit observer).
  /// Darwin's per-thread clock (`clock_gettime_nsec_np`, macOS 10.12+); 0 where there's none, so `cpuMs` reads 0.
  private static func mainThreadCPU() -> UInt64 {
    #if canImport(Darwin)
    return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    #else
    return 0
    #endif
  }

  /// The window's root over `view` (the modal layer's superview; a page card's, further up).
  private static func rootView(of view: NSView) -> RootView? {
    var next = view.superview
    while let ancestor = next {
      if let root = ancestor as? RootView { return root }
      next = ancestor.superview
    }
    return nil
  }

  private static func stop() {
    if let observer { CFRunLoopObserverInvalidate(observer) }
    observer = nil
    session = nil
  }

  private static func committed(_ activity: CFRunLoopActivity) {
    guard let session, let layer, let root = rootView(of: layer) else { return stop() }
    let now = ProcessInfo.processInfo.systemUptime
    let (bar, barLaidOut) = layer.commandBarCommitState
    let shell = root.commandBarCommitState
    let act = activity == .exit ? "exit" : "bw"
    let ms = (now - keyTime) * 1000
    if firstCommit?.session != session {
      firstCommit = FirstCommit(session: session, ms: ms, activity: act, bar: bar, barLaidOut: barLaidOut, pageLive: shell.pageLive,
                                newPage: shell.newPage, incognitoNewPage: shell.incognitoNewPage, incognito: shell.incognito,
                                rootNeedsLayout: shell.rootNeedsLayout, rowsPending: shell.rowsPending,
                                caughtUpMs: caughtUpMs, caughtUpParts: caughtUpParts, laidOutBeforeTyping: laidOutBeforeTyping)
    }
    guard logs else { return stop() }
    let cpu = mainThreadCPU()
    let flag = { (on: Bool) in on ? "1" : "0" }
    let line = "dew.cmdbar.commit +\(String(format: "%.1f", ms))ms act=\(act) bar=\(flag(bar)) barLaidOut=\(flag(barLaidOut))"
      + " typed=\(laidOutBeforeTyping.map(flag) ?? "-")"
      + " page=\(shell.pageLive ? "live" : "old") newPage=\(flag(shell.newPage)) incognitoNewPage=\(flag(shell.incognitoNewPage))"
      + " rootNeedsLayout=\(flag(shell.rootNeedsLayout))"
      + " rowsPending=\(flag(shell.rowsPending)) needsDisplay=\(flag(layer.window?.viewsNeedDisplay == true))"
      + " wallpaper=\(flag(root.app.palette.showsWallpaper)) queue=\(UpdateCycle.shared.pendingCount)"
      + " wallMs=\(String(format: "%.1f", (now - lastWall) * 1000)) cpuMs=\(String(format: "%.1f", Double(cpu &- lastCPU) / 1_000_000))"
      + " caughtUp=\(caughtUpMs.map { String(format: "%.1f", $0) } ?? "-") parts=\(caughtUpParts?.replacingOccurrences(of: " ", with: "") ?? "-")\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    lastWall = now
    lastCPU = cpu
    if now - keyTime > 0.4 { stop() }
  }
}
