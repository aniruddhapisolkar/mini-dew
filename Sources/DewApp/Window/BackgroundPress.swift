import AppKit
import ObjectiveC

/// Whether a press moves a window by its background: nothing under the pointer takes presses. Where a window moves by its
/// empty space (`MainWindow.movesByBackground`, the sign-in and setup card), this decides it in one place, for every view
/// now and later: a control, a color picker, a slider, a swatch, a field, a draggable tile never moves the window; the
/// card's margins, its words and pictures, its glass do.
///
/// Not AppKit's `isMovableByWindowBackground`: that moves the window from any view that doesn't say otherwise
/// (`mouseDownCanMoveWindow`, true for a view that isn't opaque), so a custom control's drag moved the whole window.
@MainActor
enum BackgroundPress {
  /// A press on `view` (the hit view) moves the window: neither it nor any view it's in, up to the window's content
  /// view, takes presses. Not AppKit's frame view around the content (its title bar and edges take their own presses):
  /// a hit there or on the frame's own buttons moves nothing.
  static func movesWindow(from view: NSView) -> Bool {
    let content = view.window?.contentView
    for each in sequence(first: view, next: \.superview) {
      if takesPresses(each) { return false }
      if each === content { return true }
    }
    return false
  }

  /// `view` has a press handler of its own (a mouse-down, -drag or -up, or a gesture recognizer). Every AppKit control has
  /// one; glass, stacks, scroll and clip views don't. A label's and a picture's pass the press on to the view they're in,
  /// so they count only when a subclass adds its own.
  static func takesPresses(_ view: NSView) -> Bool {
    if !view.gestureRecognizers.isEmpty { return true }
    let base: AnyClass
    if let field = view as? NSTextField, !field.isEditable, !field.isSelectable {
      base = NSTextField.self
    } else if let image = view as? NSImageView, !image.isEditable {
      base = NSImageView.self
    } else {
      base = NSView.self
    }
    return hasOwnHandler(type(of: view), over: base)
  }

  private static let handlers = [#selector(NSView.mouseDown(with:)), #selector(NSView.mouseDragged(with:)), #selector(NSView.mouseUp(with:))]
  /// By class and base: a view's class answers the same every time.
  private static var known: [Pair: Bool] = [:]

  private struct Pair: Hashable {
    let view: ObjectIdentifier
    let base: ObjectIdentifier
  }

  private static func hasOwnHandler(_ cls: AnyClass, over base: AnyClass) -> Bool {
    let key = Pair(view: ObjectIdentifier(cls), base: ObjectIdentifier(base))
    if let answer = known[key] { return answer }
    let answer = handlers.contains { class_getMethodImplementation(cls, $0) != class_getMethodImplementation(base, $0) }
    known[key] = answer
    return answer
  }
}
