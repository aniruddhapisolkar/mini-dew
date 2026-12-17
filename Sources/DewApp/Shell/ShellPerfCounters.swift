import DewCore
import Foundation
import QuartzCore

/// Counters for the shell's performance runs (`UIShellPerfTests`, explicit only): how often the shell's native parts do
/// the work an animation can make them do. Off unless a run turns them on; each hook is one static `Bool` check.
@MainActor enum ShellPerfCounters {
  static var enabled = false

  /// `BrowserContainerView.placePage` wrote a page's frame / changed its size (a Chromium resize).
  static var pageFrameWrites = 0
  static var pageResizes = 0
  /// Of those, the writes to a page already in a window: a page shown on a switch is framed before it joins its pane
  /// (`BrowserContainerView.show`), so attaching it makes none (an animated top or the settle pass still can).
  static var pageFrameWritesInWindow = 0
  /// `BrowserContainerView.show` attached a page while the page-top probe stood at another top than the layout's (a
  /// switch to a layout with another page top, before the probe is laid out).
  static var attachesAtOtherTop = 0
  /// A browser view was moved into a pane's container.
  static var browserAttaches = 0
  /// `TabListController.rebuild` ran, and its main-thread time (ms).
  static var tableRebuilds = 0
  static var tableRebuildMs = 0.0
  /// What a page card's toolbar band did with a new color on the same page (`ToolbarBandFillView.show`), by page:
  /// crossfaded (a new layer and an animation), took it at once on the layer shown, or left it as drawn.
  static var bandSteps: [UUID: [ToolbarBandFade.Step: Int]] = [:]
  /// The last time the shell did any of the above, or laid out its root (`CACurrentMediaTime`): a run waits until it has
  /// been quiet for a few frames to call an action settled.
  static var lastActivity: CFTimeInterval = 0

  /// Events through `DewApplication.sendEvent`, by `NSEvent.EventType` raw value, and the main window's cursor-rect
  /// invalidations (`MainWindow`): what a shell motion makes AppKit do under a still pointer.
  static var events: [UInt: Int] = [:]
  static var cursorRectInvalidations = 0
  /// Cursor updates (AppKit's own events, each routed with a WindowServer query) by the kind of view whose area sent them.
  static var cursorUpdateOwners: [String: Int] = [:]

  /// Until when a native (Core Animation) shell motion runs: no layout reports it, so a run waits for this too.
  static var motionUntil: CFTimeInterval = 0

  static func touch() { lastActivity = CACurrentMediaTime() }

  /// A native motion of `duration` s starts now.
  static func motion(_ duration: CFTimeInterval) {
    guard enabled else { return }
    motionUntil = max(motionUntil, CACurrentMediaTime() + duration)
  }

  static func band(_ step: ToolbarBandFade.Step, page: UUID?) {
    guard enabled, let page else { return }
    bandSteps[page, default: [:]][step, default: 0] += 1
  }

  static func reset() {
    pageFrameWrites = 0
    pageResizes = 0
    pageFrameWritesInWindow = 0
    attachesAtOtherTop = 0
    browserAttaches = 0
    tableRebuilds = 0
    tableRebuildMs = 0
    lastActivity = 0
    motionUntil = 0
    events = [:]
    cursorRectInvalidations = 0
    cursorUpdateOwners = [:]
    bandSteps = [:]
  }
}
