import AppKit
import DewCore

// The Tips cards' window (UI/Hints/HintPanel.swift's `HintPanel` and `HintHostingView`, in AppKit). The hint card and the
// tour card float over the main window in a panel of their own: a card must never take the keyboard from the page, and
// its first click has to act. Borderless, see-through, never key or main, a child of the main window so it moves with
// it. It takes clicks, but only on the card: the panel is the card's size plus the little clear room its entrance needs,
// and a press that lands on what's clear is handed on to the main window. It casts no shadow of its own: the card's
// shadow and its circle and arrow are drawn in the main window, under it (`HintSpotlightView`).

/// The cards' window.
final class HintPanel: NSPanel {
  /// Checks only (`HintChecks.enabled`: never in a published build): told each press handed on to the main window.
  static var onForward: ((NSEvent.EventType) -> Void)?
  /// A press that began off the card is the main window's until it's released.
  private var forwardsPress = false

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    takesPointer()
    // The card's shadow is drawn in the main window: a window's own shadow follows what was last drawn, so it lagged
    // behind the card's entrance.
    hasShadow = false
    isReleasedWhenClosed = false
    // Stays with its window when another app comes forward: the hints' own rules take a card down then.
    hidesOnDeactivate = false
    becomesKeyOnlyIfNeeded = true
    isMovableByWindowBackground = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// Says outright that the panel takes the pointer everywhere in its frame: a see-through window left to itself takes
  /// clicks only where the window server finds it opaque. Set both ways, since setting it to what it is may count as
  /// nothing said; again each time the panel shows.
  func takesPointer() {
    ignoresMouseEvents = true
    ignoresMouseEvents = false
  }

  /// Presses off the card's outline go to the main window, as if the panel weren't there: the press, its drags and its
  /// release, at the same place on screen.
  // Pointer action: none — plumbing: presses off a tip card go on to the window under it
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      let onCard = (contentView as? HintHostingView)?.isOnCard(event.locationInWindow) ?? true
      forwardsPress = !onCard
      if forwardsPress, handOn(event) { return }
    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      if forwardsPress, handOn(event) { return }
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      if forwardsPress {
        forwardsPress = false
        if handOn(event) { return }
      }
    default:
      break
    }
    super.sendEvent(event)
  }

  private func handOn(_ event: NSEvent) -> Bool {
    guard let parent else { return false }
    let place = parent.convertPoint(fromScreen: convertPoint(toScreen: event.locationInWindow))
    guard let copy = NSEvent.mouseEvent(with: event.type, location: place, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                                        windowNumber: parent.windowNumber, context: nil, eventNumber: event.eventNumber,
                                        clickCount: event.clickCount, pressure: event.pressure) else { return false }
    if HintChecks.enabled { Self.onForward?(event.type) }
    parent.sendEvent(copy)
    return true
  }
}

/// The panel's content view (`HintHostingView`): the card in its place with the panel's clear room round it. The first
/// click on a panel that never becomes key acts; clicks and hover count only inside the card's outline (`hitPath`, in
/// this view's top-left coordinates).
final class HintHostingView: NSView {
  var hitPath: CGPath?
  /// The pointer came onto the card, or left it.
  var onHover: ((Bool) -> Void)?
  private var hovering = false
  private var tracking: NSTrackingArea?
  /// The card shown, in its place.
  private(set) var card: HintCardView?

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Puts `card` in, in place of the one shown.
  func show(_ card: HintCardView?) {
    guard card !== self.card else { return }
    self.card?.removeFromSuperview()
    self.card = card
    if let card { addSubview(card) }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard contains(convert(point, from: superview)) else { return nil }
    return super.hitTest(point)
  }

  /// A point of the panel (its window's coordinates) is on the card.
  func isOnCard(_ point: NSPoint) -> Bool { contains(convert(point, from: nil)) }

  private func contains(_ point: NSPoint) -> Bool {
    guard let hitPath else { return false }
    return hitPath.contains(isFlipped ? point : CGPoint(x: point.x, y: bounds.height - point.y))
  }

  // A tracking area knows the pointer is on the card in a window that is never key.
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — a tip card knows the pointer is on it (it stays up while read)
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — a tip card knows the pointer is on it (it stays up while read)
  override func mouseEntered(with event: NSEvent) { hover(at: event) }
  // Pointer action: none — the same
  override func mouseMoved(with event: NSEvent) { hover(at: event) }
  // Pointer action: none — the same
  override func mouseExited(with event: NSEvent) { setHovering(false) }

  private func hover(at event: NSEvent) {
    let inside = contains(convert(event.locationInWindow, from: nil))
    setHovering(inside)
    // On the card, its own pointer each move: nothing under it sets one meanwhile (the page is shielded).
    if inside { HintPointer.show() }
  }

  private func setHovering(_ inside: Bool) {
    guard inside != hovering else { return }
    hovering = inside
    // Off the card is off its buttons too, whatever their hover says yet (a removed button may never say it ended).
    HintPointer.onCard = inside
    if !inside { HintPointer.reset() }
    onHover?(inside)
  }

  /// The card went away under a still pointer: no exit comes.
  func endHover() { setHovering(false) }
}

/// The card's pointer (HintPanel.swift's `HintPointer`): the hand on its buttons, the arrow elsewhere on
/// it. The panel is never key, and AppKit keeps cursor rects for the key window only, so a card sets its own.
@MainActor
enum HintPointer {
  /// A card's button is under the pointer (`HintMainButton`, `HintQuietButton`).
  private static var onButton = false
  /// The pointer is on a card (`HintHostingView`). Only then is the pointer the card's to set: a button's hover can end
  /// after the pointer has left the card, and the arrow then would cover the page's own pointer until its next move.
  static var onCard = false

  static func button(_ hovering: Bool) {
    onButton = hovering
    show()
  }

  static func show() {
    guard onCard, !TestLaunch.isBackground else { return }
    (onButton ? NSCursor.pointingHand : NSCursor.arrow).set()
  }

  /// The pointer went off the card: no button of it is under the pointer.
  static func reset() { onButton = false }
}
