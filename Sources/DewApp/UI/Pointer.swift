import AppKit

/// The pointing hand over a view through a cursor-update tracking area, not a cursor rect: every frame change of a view
/// with cursor rects made the window rebuild them all, and with hundreds of sidebar rows that was one long frame in
/// each slide (the shell-perf runs: about 12 times the reference build's cursor-rect invalidations).
@MainActor
final class Pointer: NSResponder {
  private let wants: () -> Bool
  private weak var view: NSView?
  /// The view whose pointer it is (`ModalHoverGate`: no pointing hand under a modal).
  var trackedView: NSView? { view }

  /// Puts the area on `view` (it follows the view's visible rect by itself); `wants` says whether the hand shows now.
  init(on view: NSView, wants: @escaping () -> Bool = { true }) {
    let launchTally = LaunchTally.begin()
    defer { LaunchTally.end("pointer.init", launchTally) }
    self.wants = wants
    self.view = view
    super.init()
    Pointer.watchOtherWindowsLeaving()
    // Pointer action: none — the pointer's look
    view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInActiveApp, .inVisibleRect], owner: self))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func cursorUpdate(with event: NSEvent) {
    (wants() && !Self.arrowHeld(over: view) && !Self.coveredByModal(view, at: event.locationInWindow)
      ? NSCursor.pointingHand : NSCursor.arrow).set()
  }

  /// Under a modal (`ModalHoverGate.covers`): the arrow. The gate's monitor holds back the cursor updates it sees, but
  /// not every way here sets the cursor goes through it.
  private static func coveredByModal(_ view: NSView?, at windowPoint: NSPoint) -> Bool {
    guard let view else { return false }
    return ModalHoverGate.covers(view, at: windowPoint)
  }

  // MARK: The arrow held

  /// Per window, the view that holds the arrow there for now: every other pointer in that window shows the arrow.
  private static let arrowHolders = NSMapTable<NSWindow, NSView>.weakToWeakObjects()

  /// While the sidebar's create menu is open, the window behind it shows the arrow over its buttons; only the "×" keeps
  /// its hand. The popover window never becomes key (the main window keeps it), so the window behind went on getting
  /// cursor updates: the pointer off the "×" onto a bottom-bar workspace button got the hand (the app's input log
  /// on a test Mac: `Pointer.cursorUpdate` of that button with the menu open).
  static func holdArrow(by holder: NSView, in window: NSWindow) {
    arrowHolders.setObject(holder, forKey: window)
  }

  /// `holder` lets the arrow go in `window` (only its own hold).
  static func releaseArrow(by holder: NSView, in window: NSWindow) {
    if arrowHolders.object(forKey: window) === holder { arrowHolders.removeObject(forKey: window) }
  }

  /// Whether a hold in `view`'s window keeps `view`'s pointer at the arrow (the holder itself and its subviews keep theirs).
  private static func arrowHeld(over view: NSView?) -> Bool {
    guard let view, let window = view.window, let holder = arrowHolders.object(forKey: window) else { return false }
    return !(view === holder || view.isDescendant(of: holder))
  }

  /// A button's pointer (`dewButtonPointer`, which every Dew button style carries): the pointing hand
  /// over `view` while `enabled` says it can be clicked, the arrow while it's disabled. Kept alive by the view.
  static func button(_ view: NSView, enabled: @escaping () -> Bool = { true }) {
    objc_setAssociatedObject(view, &buttonKey, Pointer(on: view, wants: enabled), .OBJC_ASSOCIATION_RETAIN)
  }

  /// The pointing hand over the part of `view` where `contains` (in the view's points) says a button is, the arrow
  /// elsewhere on it: set on entry and as the pointer moves. Kept alive by the view.
  static func region(_ view: NSView, contains: @escaping (NSPoint) -> Bool) {
    objc_setAssociatedObject(view, &regionKey, Region(on: view, contains: contains), .OBJC_ASSOCIATION_RETAIN)
  }

  /// Sets the cursor again for `view`'s pointers (`button`, `region`) when what they read changed: a cursor update
  /// comes only as the pointer enters. Only while the pointer is on the view in the key window.
  static func refresh(_ view: NSView) {
    // (A hidden view isn't under the pointer: another view's cursor stands.)
    guard let window = view.window, window.isKeyWindow, !view.isHiddenOrHasHiddenAncestor else { return }
    let windowPoint = window.mouseLocationOutsideOfEventStream
    let point = view.convert(windowPoint, from: nil)
    guard view.visibleRect.contains(point), owns(view, at: windowPoint) else { return }
    set(view, at: point)
  }

  /// `view`'s pointer's cursor at `point` (view points).
  private static func set(_ view: NSView, at point: NSPoint) {
    if coveredByModal(view, at: view.convert(point, to: nil)) {
      NSCursor.arrow.set()
    } else if let region = objc_getAssociatedObject(view, &regionKey) as? Region {
      region.set(at: point)
    } else if let pointer = objc_getAssociatedObject(view, &buttonKey) as? Pointer {
      (pointer.wants() && !arrowHeld(over: view) ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
  }

  private static func hasPointer(_ view: NSView) -> Bool {
    objc_getAssociatedObject(view, &buttonKey) != nil || objc_getAssociatedObject(view, &regionKey) != nil
  }

  // MARK: Another window's cursor rect

  /// The pointer leaving a cursor rect of a window it's no longer over: AppKit sets the arrow then
  /// (`+[NSCursor _clearOverrideCursorAndSetArrow]` from that window's `routeEnterExitEvent:`), and when that exit comes
  /// after the window the pointer is now over set its cursor, that arrow stays: nothing there is entered again and the
  /// pointer doesn't move. The main page's engine window (`CefNSWindow`, a cursor rect over the page) sends its exit
  /// last: from the page onto the main window's pill, the pill's hand (its region and its cursor rect, both in force)
  /// came 2 ms before that arrow, which then stood (the app's input logs, every run). So after such an exit, the view
  /// under the pointer sets its cursor again.
  /// One monitor for the app, made with the first pointer; it only looks at exits.
  private static func watchOtherWindowsLeaving() {
    guard exitMonitor == nil else { return }
    // Pointer action: none — the pointer's look (another window's cursor rect letting go)
    exitMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseExited) { event in
      nonisolated(unsafe) let e = event
      MainActor.assumeIsolated { exited(e) }
      return event
    }
  }

  private static func exited(_ event: NSEvent) {
    // A cursor rect's exit has no tracking area (a tracking area's exit goes to its owner, and AppKit sets no cursor).
    guard event.trackingArea == nil, let left = event.window else { return }
    let leftNumber = left.windowNumber
    // After AppKit's arrow: the event is sent to its window once the monitor returns.
    DispatchQueue.main.async { MainActor.assumeIsolated { setAgainOrHold(leaving: leftNumber) } }
  }

  /// While the shell moves (sidebar, Focus, split screen, side panel), the pages' engine windows slide under a still
  /// pointer and send an exit each time one leaves it, a few a toggle and some twenty a Focus one, each asking the window
  /// server which window is under the pointer (`windowNumber(at:)`, milliseconds on the main thread while the motion's
  /// frames are due). They wait as the window's cursor rects do (`MainWindow.holdCursorRects`): the last one is
  /// answered once, when that hold ends (the motion settled, or the pointer moved or clicked), so the cursor is right
  /// then. Only the key window's motion holds them, as `setAgain` sets the cursor only there: another window's motion
  /// (one still settling after ⌘`) ends with its own events, not the key window's, and would leave the arrow over a
  /// button the pointer moved onto until it settled.
  private static func setAgainOrHold(leaving leftNumber: Int) {
    if (NSApp.keyWindow as? MainWindow)?.holdsCursorForMotion == true {
      heldExit = leftNumber
      return
    }
    setAgain(leaving: leftNumber)
  }

  private static var heldExit: Int?

  /// A window's motion hold ended: an exit held through it sets the cursor again now, or when the press ends if a
  /// click ended the hold (its mouse-down, where `setAgain` leaves the cursor to the press).
  static func motionHoldEnded() {
    guard let leftNumber = heldExit else { return }
    heldExit = nil
    guard NSEvent.pressedMouseButtons != 0 else {
      setAgain(leaving: leftNumber)
      return
    }
    if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
    // Pointer action: none — the pointer's look (an exit held through a motion, answered as the click that ended it
    // lets go)
    pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .rightMouseUp, .otherMouseUp]) { event in
      // After the release reaches its window, with no button down; held again if the click started another motion.
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let monitor = pressMonitor else { return }
          NSEvent.removeMonitor(monitor)
          pressMonitor = nil
          setAgainOrHold(leaving: leftNumber)
        }
      }
      return event
    }
  }

  private static var pressMonitor: Any?

  /// Sets the cursor again from the view under the pointer, in the window it's over, unless that's the window it left
  /// (that window's own enter and cursor update follow its exit). Only in the key window, as AppKit's own cursor rects
  /// and cursor updates (and `refresh`): with another window key (the sidebar create menu's popover), a button under
  /// the pointer in a window behind it shows no hand (the pointer off the "×" onto a bottom-bar workspace button,
  /// which this set to the hand).
  private static func setAgain(leaving leftNumber: Int) {
    // Not with a button held: a drag or a press has the cursor its own way.
    guard NSApp.isActive, NSEvent.pressedMouseButtons == 0 else { return }
    let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
    guard number != leftNumber, let window = NSApp.windows.first(where: { $0.windowNumber == number }),
          window.isKeyWindow, let content = window.contentView else { return }
    let root = content.superview ?? content
    let windowPoint = window.mouseLocationOutsideOfEventStream
    // The view hit there, then up: the first view with a pointer of its own sets it (as `owns` decides); none: the
    // cursor stays whatever set it (the page's own, a text field's cursor rect).
    var next = root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
    while let view = next {
      if hasPointer(view) {
        let point = view.convert(windowPoint, from: nil)
        if !view.isHiddenOrHasHiddenAncestor, view.visibleRect.contains(point) { set(view, at: point) }
        return
      }
      next = view.superview
    }
  }

  private static var exitMonitor: Any?

  /// Whether the cursor at `windowPoint` is `view`'s to set: going up from the view hit there, `view` comes before any
  /// other view with a pointer of its own (a scrim over it, or a button inside it with its own pointer, wins). With no
  /// pointer on the way up, `view` still has it when the hit view holds it (a busy button lets its clicks through to
  /// its parent).
  private static func owns(_ view: NSView, at windowPoint: NSPoint) -> Bool {
    guard let content = view.window?.contentView else { return false }
    let root = content.superview ?? content
    guard let hit = root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint) else { return false }
    var next: NSView? = hit
    while let candidate = next {
      if candidate === view { return true }
      if hasPointer(candidate) { return false }
      next = candidate.superview
    }
    return view.isDescendant(of: hit)
  }

  private nonisolated(unsafe) static var buttonKey: UInt8 = 0
  private nonisolated(unsafe) static var regionKey: UInt8 = 0

  /// `region`'s area: the cursor follows `contains` on entry and on every move.
  @MainActor
  private final class Region: NSResponder {
    private weak var view: NSView?
    private let contains: (NSPoint) -> Bool

    init(on view: NSView, contains: @escaping (NSPoint) -> Bool) {
      self.view = view
      self.contains = contains
      super.init()
      Pointer.watchOtherWindowsLeaving()
      // Pointer action: none — the pointer's look
      view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func cursorUpdate(with event: NSEvent) { set(event) }
    // Pointer action: none — the pointer's look
    override func mouseMoved(with event: NSEvent) { set(event) }

    private func set(_ event: NSEvent) {
      guard let view else { return }
      // Under a modal: the arrow (its own cursor updates and moves come straight here, not through `set(_:at:)`).
      if Pointer.coveredByModal(view, at: event.locationInWindow) { return NSCursor.arrow.set() }
      guard Pointer.owns(view, at: event.locationInWindow) else { return }
      set(at: view.convert(event.locationInWindow, from: nil))
    }

    func set(at point: NSPoint) {
      (contains(point) && !Pointer.arrowHeld(over: view) ? NSCursor.pointingHand : NSCursor.arrow).set()
    }
  }
}
