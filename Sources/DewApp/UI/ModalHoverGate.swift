import AppKit
import DewCore

/// Hover stops under a modal: with Settings, Lazy Search, ⌘K or a question up in a browser window, nothing
/// under it lights, grows or shows the pointing hand, and one lit as it opens goes out on the next move. AppKit sends a
/// view's tracking areas their enters, exits and cursor updates whatever is drawn over them, so without the gate every
/// button under the modal's backdrop still hovered.
///
/// One gate for the whole window, not each view: a local monitor holds back the enters and cursor updates of views
/// under a modal (and their exits), and on a move it takes the hover off a view the pointer is still on once a modal
/// covers it, and gives it back once nothing does. What a modal shows (`ModalLayer`, the shell's
/// `ShellModalLayer`, a page's card layer `PageCardsLayerView`) and the toasts keep their own hover. A page's own card
/// covers only its page (`PageCards.covers`): the sidebar, the top bar and the other pane hover on. Follows
/// `AppState.isAnyModalShowing` and the pages' cards, so toasts never stop it; mini-windows aren't touched.
///
/// Some sidebar views keep their hover under a modal (`HoversUnderModal`): the New Page row still lights under
/// Settings' close button. The page rows don't: their list hands their hover out only where nothing covers them
/// (`isFrontmost`).
@MainActor
enum ModalHoverGate {
  /// Weakly holds the tracked view so closing a window while hovering never retains a view or its `AppState`.
  private struct Tracked {
    let area: NSTrackingArea
    weak var view: NSView?
  }
  /// Areas whose owner got its enter and no exit yet, and areas whose enter was held back (the owner thinks the pointer
  /// is outside), by area.
  private static var entered: [ObjectIdentifier: Tracked] = [:]
  private static var held: [ObjectIdentifier: Tracked] = [:]
  private static let shellLayers = NSMapTable<NSWindow, ShellModalLayer>.weakToWeakObjects()
  private static var monitor: Any?
  /// Where the pointer was when the gate went in, until it first moves from there (nil after). AppKit hands a tracking
  /// area its enter as the area goes in under a pointer that's just sitting there (a virtual machine parks it over the
  /// window at launch): the section's ⋮, Clear in red over struck pages, the sidebar's boxed buttons and the divider's
  /// grabber lit with no move. Hover waits for the pointer to move, so until it does enters are held back and handed
  /// out where the pointer still is once it moves.
  private static var restingPointer: NSPoint?

  /// Once, as the first browser window's root is made.
  static func install() {
    guard monitor == nil else { return }
    restingPointer = NSEvent.mouseLocation
    // Pointer action: none — plumbing: hover stops under a modal, and waits for the pointer's first move
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseEntered, .mouseExited, .mouseMoved, .cursorUpdate, .leftMouseDown,
                                                          .rightMouseDown]) { event in
      let passes = MainActor.assumeIsolated { filter(event) != nil }
      return passes ? event : nil
    }
  }

  private static func filter(_ event: NSEvent) -> NSEvent? {
    // The pointer's first move since the gate went in: what was held for it goes out where the pointer is.
    if let resting = restingPointer, NSEvent.mouseLocation != resting {
      restingPointer = nil
      if event.type != .mouseMoved { moved(event) }
    }
    switch event.type {
    case .mouseEntered:
      guard let area = event.trackingArea, let view = owner(of: area) else { return event }
      let key = ObjectIdentifier(area)
      if restingPointer != nil {
        held[key] = Tracked(area: area, view: view)
        return nil
      }
      if covers(view, at: event.locationInWindow) {
        held[key] = Tracked(area: area, view: view)
        return nil
      }
      if entered.count > 64 { entered = entered.filter { $0.value.view?.window != nil } }
      entered[key] = Tracked(area: area, view: view)
      return event
    case .mouseExited:
      guard let area = event.trackingArea else { return event }
      let key = ObjectIdentifier(area)
      entered[key] = nil
      // Its owner never had the enter.
      return held.removeValue(forKey: key) == nil ? event : nil
    case .cursorUpdate:
      guard let area = event.trackingArea, let view = owner(of: area) ?? (area.owner as? Pointer)?.trackedView,
            covers(view, at: event.locationInWindow) else { return event }
      NSCursor.arrow.set()
      return nil
    case .mouseMoved:
      moved(event)
      return event
    default:
      return event
    }
  }

  /// The pointer moved in `event`'s window: a hovered view a modal now covers loses its hover, a held one nothing covers
  /// gets it back. Views gone from the window are forgotten.
  private static func moved(_ event: NSEvent) {
    guard let window = event.window else { return }
    let modalShowing = (window.windowController as? MainWindowController)?.app.isAnyModalShowing == true
    // Fast path: when no modal is open in this window and nothing is held back, pointer moves do zero work or allocs.
    guard modalShowing || !held.isEmpty else { return }
    guard !entered.isEmpty || !held.isEmpty else { return }
    let point = event.locationInWindow
    var deadEntered: [ObjectIdentifier] = []
    if modalShowing {
      for (key, item) in entered {
        guard let view = item.view, let itemWindow = view.window else {
          deadEntered.append(key)
          continue
        }
        guard itemWindow === window, contains(item.area, view, point), covers(view, at: point) else { continue }
        entered[key] = nil
        held[key] = item
        if let exit = enterExit(.mouseExited, area: item.area, like: event) { view.mouseExited(with: exit) }
      }
      for key in deadEntered { entered[key] = nil }
    }
    var deadHeld: [ObjectIdentifier] = []
    for (key, item) in held {
      guard let view = item.view, let itemWindow = view.window else {
        deadHeld.append(key)
        continue
      }
      guard itemWindow === window else { continue }
      guard contains(item.area, view, point) else {
        held[key] = nil   // the pointer left it while held: its exit may never come
        continue
      }
      guard !modalShowing || !covers(view, at: point) else { continue }
      held[key] = nil
      entered[key] = item
      if let entry = enterExit(.mouseEntered, area: item.area, like: event) { view.mouseEntered(with: entry) }
    }
    for key in deadHeld { held[key] = nil }
  }

  /// A view under a modal in its browser window at `windowPoint`: one of the window's own, or a page's own card over
  /// that page (`PageCards.covers`: only its page, so the rest of the window hovers).
  static func covers(_ view: NSView, at windowPoint: NSPoint) -> Bool {
    guard !(view is HoversUnderModal), let window = view.window, let controller = window.windowController as? MainWindowController,
          !isModalOwn(view) else { return false }
    if controller.app.isAnyModalShowing {
      if controller.app.isCommandModalShowing { return true }
      // The shell's own modal: under it, except where nothing of it takes the click.
      guard let shell = shellLayer(in: window), let parent = shell.superview else { return true }
      if shell.hitTest(parent.convert(windowPoint, from: nil)) != nil { return true }
    }
    return PageCards.covers(windowPoint: windowPoint, in: window)
  }

  /// Shown by a modal (or a toast): keeps its own hover.
  private static func isModalOwn(_ view: NSView) -> Bool {
    var v: NSView? = view
    while let at = v {
      if at is ModalLayer || at is ShellModalLayer || at is PageCardsLayerView || at is Toasts || at is ToastHostingView { return true }
      v = at.superview
    }
    return false
  }

  private static func shellLayer(in window: NSWindow) -> ShellModalLayer? {
    if let cached = shellLayers.object(forKey: window), cached.window === window { return cached }
    func find(_ view: NSView) -> ShellModalLayer? {
      if let layer = view as? ShellModalLayer { return layer }
      for sub in view.subviews { if let found = find(sub) { return found } }
      return nil
    }
    guard let root = window.contentView?.superview ?? window.contentView, let found = find(root) else { return nil }
    shellLayers.setObject(found, forKey: window)
    return found
  }

  private static func owner(of area: NSTrackingArea) -> NSView? {
    guard let view = area.owner as? NSView, view.window != nil else { return nil }
    return view
  }

  private static func contains(_ area: NSTrackingArea, _ view: NSView, _ windowPoint: NSPoint) -> Bool {
    let rect = area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect
    return rect.contains(view.convert(windowPoint, from: nil))
  }

  private static func enterExit(_ type: NSEvent.EventType, area: NSTrackingArea, like event: NSEvent) -> NSEvent? {
    guard let window = event.window else { return nil }
    return NSEvent.enterExitEvent(with: type, location: event.locationInWindow, modifierFlags: event.modifierFlags,
                                  timestamp: event.timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                  trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil)
  }
}

/// A view `ModalHoverGate` leaves alone: its hover goes on under a modal. The New Page row
/// (`CreatePageButtonView`) and the line's Tidy and Clear (`WorkspaceActionsRow`).
@MainActor
protocol HoversUnderModal: NSView {}
