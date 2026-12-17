import AppKit

/// Who holds a window unmovable while the pointer is over their controls in its title-bar strip (the top bar's, the
/// sidebar strip's): there the window server would drag the window from a press instead of the control taking it. Each
/// holder lets go of its own hold, and the window is movable again only once none holds it: one bar's exit can't free
/// the window under the other's controls (the pointer going up from the title row into the strip, whose exit and entry
/// come in either order). The system zoom button's hover makes it movable on its own (`TrafficLights`), as before.
@MainActor
enum WindowMoveHold {
  private static var holders: [ObjectIdentifier: Set<ObjectIdentifier>] = [:]

  static func hold(_ window: NSWindow, by owner: AnyObject) {
    holders[ObjectIdentifier(window), default: []].insert(ObjectIdentifier(owner))
    if window.isMovable { window.isMovable = false }
  }

  static func release(_ window: NSWindow, by owner: AnyObject) {
    let key = ObjectIdentifier(window)
    holders[key]?.remove(ObjectIdentifier(owner))
    guard holders[key]?.isEmpty ?? true else { return }
    holders[key] = nil
    if !window.isMovable { window.isMovable = true }
  }

  private struct Watched { weak var view: (any WindowMoveHolding)? }
  private static var watched: [Watched] = []

  /// `view` decides its hold on its own pointer moves, and again when `recheck` asks.
  static func watch(_ view: any WindowMoveHolding) {
    watched.removeAll { $0.view == nil }
    watched.append(Watched(view: view))
  }

  /// What's under a still pointer changed with no move to tell the bars: a button arrived there (the docked sidebar's
  /// toggle where the floating panel's was), so the window was movable under it until the pointer moved. Each of
  /// `window`'s bars holds or lets go for where the pointer is now, as a move there would have it. Only with `window`
  /// the one under the pointer: under another window over it (a picture-in-picture video) no move would reach the bars,
  /// and a hold taken there would keep the window unmovable until the pointer next crossed them.
  static func recheck(_ window: NSWindow) {
    guard NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return }
    watched.removeAll { $0.view == nil }
    let point = window.mouseLocationOutsideOfEventStream
    for view in watched.compactMap(\.view) where view.window === window { view.recheckWindowHold(at: point) }
  }
}

/// A view that holds its window unmovable while the pointer is over its controls (`WindowMoveHold.hold`).
@MainActor
protocol WindowMoveHolding: NSView {
  /// Holds or lets go for the pointer at `point` (window coordinates), as its own pointer moves do.
  func recheckWindowHold(at point: NSPoint)
}
