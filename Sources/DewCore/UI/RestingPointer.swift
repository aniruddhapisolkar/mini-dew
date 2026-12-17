import AppKit

/// Where the pointer was when a list's rows last changed under it (they appeared, the text changed, new results came,
/// the keyboard scrolled them). A hover while the pointer is still there is the rows moving under a resting pointer, not
/// the person pointing: it doesn't take the highlight. The first hover after the pointer has moved does.
///
/// Without this, a pointer resting where the command bar's rows open would take the highlight from the first row as
/// the typed rows came in, once a 0.2 s block after the list appeared had run out, so ⏎ would open the row under it.
///
/// Hovers are checked as they come (`pointerMoved`), with no watcher. The command bar's and the list modals' rows keep
/// which row the pointer is in, and their list reports moves while a hover is held back, so the first move of a pointer
/// that rested on a row highlights that row without its having to leave and come back, as in a macOS menu. Once the
/// pointer has moved, a move costs the list one nil check.
public struct RestingPointer {
  /// Where the pointer is, in screen coordinates: `NSEvent.mouseLocation` (in background test runs the test's own
  /// pointer, `E2EVirtualPointer`). Tests give their own.
  private let location: @MainActor () -> CGPoint
  /// Where it rested when the rows last changed; nil once it has moved since.
  public private(set) var restingAt: CGPoint?

  public init(location: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation }) {
    self.location = location
  }

  /// The rows change under the pointer now: hovers count again once it moves.
  @MainActor public mutating func rest() {
    restingAt = location()
  }

  /// Whether a hover now is the person's: the pointer is more than a point from where it rested. True once, then for
  /// every hover until the rows change again.
  @MainActor public mutating func pointerMoved() -> Bool {
    guard let resting = restingAt else { return true }
    let pointer = location()
    guard abs(pointer.x - resting.x) >= 1 || abs(pointer.y - resting.y) >= 1 else { return false }
    restingAt = nil
    return true
  }
}
