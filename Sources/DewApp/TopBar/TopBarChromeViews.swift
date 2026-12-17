import AppKit
import DewCore

// AppKit pieces of the top bar. Hover here comes from `NSTrackingArea`s, which are geometric, so views drawn on top
// don't block them.

final class TopBarChromeNSView: TopBarTrackingNSView {
  var alwaysShowTopBar = true
  /// The menu has "Always show top bar": not with the sidebar at the top (`SidebarPlacement.topBarHidesWithSidebar`).
  var offersAlwaysShowTopBar = true
  var setAlwaysShowTopBar: (@MainActor (Bool) -> Void)?
  var customizeButtons: (@MainActor () -> Void)?
  /// The sidebar's empty-space menu, on the strip at the top's own drag surface (`SidebarEmptySpaceMenu`).
  var emptySpaceMenu: (@MainActor () -> NSMenu?)?

  /// An accessibility element of its own (a group, with `TopBarWindowChrome.identifier`), so the strip a person drags
  /// can be found from outside the app. Only what it reports changes: not its hit testing or how it moves the window.
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .group }
  /// Named, so VoiceOver doesn't stop on a bare "group".
  override func accessibilityLabel() -> String? { "Title bar" }

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  // Pointer action: top-bar-drag, empty-chrome-click
  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    // Pointer action: top-bar-drag
    if event.clickCount >= 2 {
      window.zoom(nil)
      return
    }
    // Modern: a click (not a drag) on the empty strip leaves the page's field (`EmptyChromeClick`). With the page holding
    // the keyboard it keeps it; a Dew field that had it (a rename) ends, and the keyboard goes home (`KeyboardHome`).
    // Classic: the page gets the keyboard back with its caret where it was.
    let leaves = EmptyChromeClick.leavesField(in: window)
    if !(leaves && EmptyChromeClick.pageHasKeyboard(in: window)) { window.makeFirstResponder(nil) }
    let origin = window.frame.origin
    window.performDrag(with: event)
    if leaves, window.frame.origin == origin { EmptyChromeClick.clicked(in: window) }
  }

  // Pointer action: top-bar-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    if let emptySpaceMenu { return emptySpaceMenu() }
    guard setAlwaysShowTopBar != nil else { return nil }
    let menu = offersAlwaysShowTopBar
      ? TopBarMenus.alwaysShowTopBarMenu(isOn: alwaysShowTopBar, target: self, action: #selector(toggleAlwaysShowTopBar)) : NSMenu()
    if customizeButtons != nil {
      if !menu.items.isEmpty { menu.addItem(.separator()) }
      let item = NSMenuItem(title: "Customize Buttons", action: #selector(customize), keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    return menu.items.isEmpty ? nil : menu
  }

  @objc private func toggleAlwaysShowTopBar() {
    setAlwaysShowTopBar?(!alwaysShowTopBar)
  }

  @objc private func customize() { customizeButtons?() }
}

@MainActor
enum TopBarMenus {
  static func alwaysShowTopBarMenu(isOn: Bool, target: AnyObject, action: Selector) -> NSMenu {
    let menu = NSMenu()
    let item = NSMenuItem(title: "Always show top bar", action: action, keyEquivalent: "")
    item.target = target
    item.state = isOn ? .on : .off
    menu.addItem(item)
    return menu
  }
}

/// NSView reporting pointer enter/exit through a tracking area; also reports the initial state when the view appears
/// under the pointer (a floating top bar revealed by the top-edge hover).
class TopBarTrackingNSView: NSView {
  /// Final, as nothing overrides it: a non-whole-module build mangled its type without the main actor here and with it in
  /// a subclass's metadata, which then named a getter that doesn't exist (the app's Debug link failed on it).
  final var onHover: (@MainActor (Bool) -> Void)?
  /// The pointing hand over it, as a cursor rect. Not in hidden-desktop test runs, which never own the pointer.
  final var pointer = false {
    didSet { if pointer != oldValue { window?.invalidateCursorRects(for: self) } }
  }
  /// A button's held-down state for its press animation: true on mouse-down, false when let go, dragged out, or
  /// canceled.
  final var onPress: (@MainActor (Bool) -> Void)?
  private var trackingArea: NSTrackingArea?
  private(set) var isHovering = false
  private(set) final var isPressed = false

  override func resetCursorRects() {
    super.resetCursorRects()
    if pointer, !TestLaunch.isBackground { addCursorRect(bounds, cursor: .pointingHand) }
  }

  final func setPressed(_ pressed: Bool, report: Bool = true) {
    guard pressed != isPressed else { return }
    isPressed = pressed
    if report { onPress?(pressed) }
  }

  /// Whether `event` is over the view.
  final func contains(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }

  /// One area for the view's life: `.inVisibleRect` keeps it on the view as it moves and resizes. It was made anew at
  /// every geometry change, and AppKit sends no exit for an area taken away: the title's handle narrows as its hover
  /// brings reload in, so a quick pointer that left while it laid out kept the pill hovered (reload and the website's
  /// scheme showing) until it came back (found by hand).
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea, trackingAreas.contains(where: { $0 === trackingArea }) { return }
    var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
    if tracksMoves { options.insert(.mouseMoved) }
    // Pointer action: none — the buttons' hover look
    let area = NSTrackingArea(rect: .zero, options: options, owner: self)
    addTrackingArea(area)
    trackingArea = area
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window != nil else {
      // Gone (the window closed, the button removed) while held or hovered: no mouse-up or exit will come. The hover's
      // end is reported (deferred, never inside a view update): Back taken away under the pointer on the first page
      // stayed hovered, and came back grown with no tooltip.
      setPressed(false, report: false)
      endHover()
      return
    }
    reportHoverUnderPointer()
  }

  /// Ends the hover without an exit from AppKit (taken away or hidden); reported deferred, never inside a view update.
  final func endHover() {
    guard isHovering else { return }
    isHovering = false
    let report = onHover
    Task { @MainActor in report?(false) }
  }

  /// Reports the hover when the view appears under a still pointer. Deferred, out of the layout that placed it. A
  /// hidden view isn't hovered.
  final func reportHoverUnderPointer() {
    Task { @MainActor [weak self] in
      guard let self, let window = self.window, !self.isHiddenOrHasHiddenAncestor else { return }
      let location = window.mouseLocationOutsideOfEventStream
      if self.bounds.contains(self.convert(location, from: nil)), self.takesHover { self.setHovering(true) }
    }
  }

  /// Whether the pointer inside the view hovers it. Yes here; the back and forward buttons say no under a modal.
  var takesHover: Bool { true }
  /// Moves inside the view come too, for a view whose `takesHover` can change while the pointer is in it (a modal
  /// opening over it, or closing).
  var tracksMoves: Bool { false }

  // Pointer action: none — the buttons' hover look
  override func mouseEntered(with event: NSEvent) { setHovering(takesHover) }
  // Pointer action: none — the buttons' hover look
  override func mouseExited(with event: NSEvent) { setHovering(false) }

  func setHovering(_ hovering: Bool) {
    guard hovering != isHovering else { return }
    isHovering = hovering
    onHover?(hovering)
  }
}

final class TopBarHistoryButtonNSView: TopBarTrackingNSView {
  var onClick: (@MainActor () -> Void)?
  var isEnabled = true {
    didSet {
      guard isEnabled != oldValue else { return }
      if !isEnabled {
        cancelPress()
        setHovering(false)
      }
      window?.invalidateCursorRects(for: self)
    }
  }
  /// A modal was up when the pointer was last seen over it (Settings, Lazy Search, a question): no hover look, tooltip
  /// or pointing hand, as for the buttons beside it.
  private var covered = false {
    didSet { if covered != oldValue { window?.invalidateCursorRects(for: self) } }
  }

  /// A modal opening or closing with the pointer still on the button shows on the next move inside it.
  override var tracksMoves: Bool { true }

  override var takesHover: Bool {
    guard isEnabled else { return false }
    covered = isUnderDewModal
    return !covered
  }

  // Pointer action: none — the buttons' hover look
  override func mouseMoved(with event: NSEvent) { setHovering(takesHover) }

  override func resetCursorRects() {
    if isEnabled && !covered { super.resetCursorRects() }
  }
  var onLongPress: (@MainActor (NSView, NSEvent) -> Void)?
  private var pressTask: Task<Void, Never>?
  private var pressEvent: NSEvent?
  private var longPressFired = false

  static let longPressDuration: Duration = .milliseconds(500)

  override var mouseDownCanMoveWindow: Bool { false }

  // Pointer action: history-hold
  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    longPressFired = false
    pressEvent = event
    setPressed(true)
    pressTask?.cancel()
    pressTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: Self.longPressDuration) } catch { return }
      guard let self, self.isEnabled, let event = self.pressEvent else { return }
      self.longPressFired = true
      self.pressTask = nil
      // The history menu takes the mouse from here: no mouse-up comes.
      self.setPressed(false)
      self.onLongPress?(self, event)
    }
  }

  /// Dragged out: no longer looks held (a release there doesn't click; holding still opens the history menu, as before).
  // Pointer action: history-hold
  override func mouseDragged(with event: NSEvent) {
    guard isEnabled, pressEvent != nil else { return }
    setPressed(contains(event) && !longPressFired)
  }

  // Pointer action: history-hold
  override func mouseUp(with event: NSEvent) {
    guard isEnabled else { return }
    let wasLongPress = longPressFired
    setPressed(false)
    cancelPress()
    guard !wasLongPress else { return }
    if contains(event) { onClick?() }
  }

  /// Also when the button goes away (`dismantleNSView`): its pressed look goes with it, unreported.
  func cancelPress() {
    pressTask?.cancel()
    pressTask = nil
    pressEvent = nil
    longPressFired = false
    setPressed(false, report: false)
  }
}

/// A page's address in its top bar, as its handle,
/// over the title's click area: a click edits the link, as the button under it does; a drag from the title picks the
/// page up (`DragController.beginAddressDrag`) for the other pane to take; a drag from beside the title moves the window
/// (`performDrag`, as the bar's empty space, `TopBarChromeNSView`). The window server moves the window from none of the
/// top bar (`RootHostingView.opaqueRectForWindowMoveWhenInTitlebar`), so what a drag does is this view's to say.
/// A mini-window's title has one too, carrying no page: a drag anywhere on it moves the window.
final class PageAddressHandleNSView: TopBarTrackingNSView {
  var onClick: (@MainActor () -> Void)?
  /// The drag went past the slop from the title: picks the page up. Returns whether it did.
  var onDrag: (@MainActor () -> Bool)?
  /// Where in it (x, its own space) a press is on the title, and a drag carries the page; beside it a drag moves the window.
  var pageSpan: ClosedRange<CGFloat>?
  private var down: NSEvent?
  private var dragging = false

  /// How far the pointer goes before a press is a drag (pt): past a click's wobble (3.6–5.7 pt measured, 2026-11-25), so
  /// a click on the title edits the link and never carries the page or moves the window. The main window's and a
  /// mini-window's alike.
  static let slop: CGFloat = 6
  /// It takes the first click into an inactive window (a mini-window's: one opened behind by a link drags at once).
  var acceptsFirstClick = false

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstClick }

  /// A click held on a Force Touch trackpad sends pressure events with the press, and they stay here. Passed on
  /// (NSView's default), they reached the title under the handle, which took them as a press of its own: the title
  /// stayed pressed in through a drag, and the address editor opened as the pressure let go (a mini-window dragged by
  /// its title).
  // Pointer action: none — a held trackpad's pressure, kept from the button under the handle
  override func pressureChange(with event: NSEvent) {}

  // Pointer action: side-page-bar-drag
  override func mouseDown(with event: NSEvent) {
    down = event
    dragging = false
    setPressed(true)
  }

  // Pointer action: side-page-bar-drag
  override func mouseDragged(with event: NSEvent) {
    guard let down, !dragging else { return }
    let dx = event.locationInWindow.x - down.locationInWindow.x, dy = event.locationInWindow.y - down.locationInWindow.y
    guard hypot(dx, dy) >= Self.slop, let window else { return }
    setPressed(false)
    if pageSpan?.contains(convert(down.locationInWindow, from: nil).x) == true, onDrag?() == true {
      dragging = true
      return
    }
    // Beside the title (or a page that can't be carried): the window moves with the pointer, as from the bar's empty space.
    self.down = nil
    window.performDrag(with: down)
  }

  // Pointer action: side-page-bar-drag
  override func mouseUp(with event: NSEvent) {
    let click = down != nil && !dragging && contains(event)
    down = nil
    dragging = false
    setPressed(false)
    if click { onClick?() }
  }
}
