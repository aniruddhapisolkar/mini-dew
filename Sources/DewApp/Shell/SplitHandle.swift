import AppKit
import DewCore

/// The split screen's handle between the cards: a 4 × 40 pt pill on the frame's medium highlight, the accent while
/// hovered or dragged (at 70 % while dragged), stretched to 115 % tall then (99 % otherwise), on the interactive spring;
/// an 80 pt tall hit area the gutter's width. Dragging it sets the side page's width directly (no animation,
/// rubber-banded past its limits); dragged under the minimum the panel shuts at once, back over it (or dragged out from a
/// shut panel) it opens to the pointer, both on the interactive spring (response 0.15, damping 0.86), then follows the
/// pointer again. Letting go changes nothing more. A double click shows or hides the panel (fastSnap). The frame-resize
/// pointer over it (none in hidden-desktop tests). A drag cut off (the window closing) ends there, its width saved.
@MainActor
final class SplitHandle: NSView {
  private let app: AppState
  private let pill = StillLayer()
  /// Short hover-intent wait before accenting and stretching the handle on quick pane crossings; drag responds at once.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var hovering: Bool { hoverIntent.isActive }
  private var dragStart: (width: CGFloat, x: CGFloat)?
  /// Whether this press has moved past `clickSlop`: from then on the panel follows the pointer, back inside it too.
  private var dragMoved = false
  /// How far a press may move and still be a click (a trackpad click can drift a point or two).
  private static let clickSlop: CGFloat = 3
  private var tracking: NSTrackingArea?
  private var observation: StateObservation?
  /// The pill's two fills, read outside layout (`place` runs in the root's layout pass).
  private var fills: (accent: NSColor, rest: NSColor) = (.clear, .clear)
  /// `PointerStylePolicy.hiddenDesktopTest`: windows kept on their own desktop (background mode or `--dev-space`) set
  /// no pointer style.
  private static let hiddenDesktopTest = TestLaunch.keepsOwnDesktop

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    hoverIntent.onChange = { [weak self] _ in self?.update(animated: true) }
    pill.bounds = CGRect(x: 0, y: 0, width: 4, height: 40)
    // A 5 pt continuous rounded rectangle (at most half the 4 pt width): the layer's own background in Core Animation's
    // continuous corner of 2, byte for byte the reference capture at scale 0.99, 1 and 1.15 (test harness; the
    // circular corner was 12 px up to 9 levels off at each end, typing-look captures).
    pill.cornerRadius = 2
    pill.cornerCurve = .continuous
    pill.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(), "transform": NSNull(), "opacity": NSNull()]
    layer?.addSublayer(pill)
    observation = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      r.add(self?.app.palette.accent)
      r.add(self?.app.palette.background)
      return r
    }, changed: { [weak self] _ in
      self?.readFills()
      self?.update(animated: false)
    })
    readFills()
  }

  /// The accent and the frame's medium highlight, as dynamic colors (each resolves in the view's appearance).
  private func readFills() {
    fills = (app.palette.accent, app.palette.background.highlighted(.medium))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Places the handle's hit area round `frame` (the pill's), as SplitHandleView's offset does.
  func place(handle frame: CGRect, gutterWidth: CGFloat, motion: Animation?) {
    // Its origin on a pixel: a card of an odd height put the pill on a half point and it was drawn half a pixel high,
    // its ends up to 30 levels off (typing-look captures in a 664 pt window).
    let unsnapped = CGRect(x: frame.minX - (gutterWidth - 4) / 2, y: frame.minY - 20, width: gutterWidth, height: 80)
    let area = superview.map { PixelSnap.snap(unsnapped, in: $0) } ?? unsnapped
    LayerMotion.set(self, frame: area, animation: motion)
    pill.position = CGPoint(x: gutterWidth / 2, y: 40)
    // Moved out from under the pointer (the split closed, the window resized): no longer hovered. A tracking area only
    // says so on the next mouse move, so the handle stayed in its hover look at the window's edge (measured:
    // accent and 1.15 tall behind a Peek).
    if (hoverIntent.isHovered || hoverIntent.isActive), dragStart == nil, let window,
       !area.contains(superview?.convert(window.mouseLocationOutsideOfEventStream, from: nil) ?? .zero) {
      hoverIntent.reset()
    }
    update(animated: false)
  }

  private func update(animated: Bool) {
    let active = hovering || dragStart != nil
    let appearance = effectiveAppearance
    let spring = animated ? AnimationPolicy.app(.interactiveSpring()) : nil
    LayerMotion.replace(pill, "backgroundColor", to: (active ? fills.accent : fills.rest).cgColor(in: appearance),
                            animation: spring)
    LayerMotion.replace(pill, "transform.scale.y", to: active ? 1.15 : 0.99, animation: spring)
    // The drag's own change isn't animated (only the hover is, `animationWrapper(_:value: hovering)`).
    LayerMotion.set(pill, "opacity", to: dragStart != nil ? 0.7 : 1, animation: nil)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    update(animated: false)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: split-resize
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: split-resize
  override func mouseEntered(with event: NSEvent) { hoverIntent.setHovering(true) }
  // Pointer action: split-resize
  override func mouseExited(with event: NSEvent) { hoverIntent.setHovering(false) }

  override func viewDidHide() {
    super.viewDidHide()
    hoverIntent.reset()
    update(animated: false)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      hoverIntent.reset()
      update(animated: false)
    }
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    guard !Self.hiddenDesktopTest else { return }
    addCursorRect(bounds, cursor: .frameResize(position: .left, directions: .all))
  }

  // Pointer action: split-resize
  override func mouseDown(with event: NSEvent) {
    // Pointer action: split-resize
    if event.clickCount == 2 {
      // Not in an animated transaction, as ⌘→ (`AppState.toggleSplitScreen`): the root's width animation moves it
      // (`RootView.implicitMotion`).
      app.rightPanel.toggleShowing()
      app.refreshDisplayedTabs()
      return
    }
    dragStart = (app.rightPanel.showing ? app.rightPanel.width : 0, event.locationInWindow.x)
    update(animated: false)
  }

  // Pointer action: split-resize
  override func mouseDragged(with event: NSEvent) {
    guard let start = dragStart else { return }
    // A press, or a click that drifts a point or two, sets no width: it would save the width the window fitted the panel
    // to as the one chosen (`RightPanelState.fitToWindow` gives the chosen one back in a wider window).
    if !dragMoved {
      guard abs(event.locationInWindow.x - start.x) >= Self.clickSlop else { return }
      dragMoved = true
      (window as? MainWindow)?.setDividerResize(true)
    }
    // The panel follows the pointer: no animation, and none of the root's implicit ones (a spring on every drag event
    // re-laid out the window and resized both pages on each of its frames), but for crossing the minimum, which the root
    // springs (`RightPanelState.dividerCrossed`, `RootView.implicitMotion`): plain writes, rule 12.
    AnimationTransaction.withoutAnimations {
      app.rightPanel.dragDivider(to: start.width - (event.locationInWindow.x - start.x))
    }
  }

  /// A drag cut off without its end (the handle leaves its window mid-drag, the window closing): it ends here, so the
  /// panel's width is saved (`RightPanelState` holds what a drag would save until it ends; SplitHandleView's onDisappear).
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    guard newWindow !== window, dragStart != nil else { return }
    if dragMoved { (window as? MainWindow)?.setDividerResize(false) }
    dragStart = nil
    dragMoved = false
    app.rightPanel.endDividerDrag()
  }

  // Pointer action: split-resize
  override func mouseUp(with event: NSEvent) {
    guard dragStart != nil else { return }
    if dragMoved { (window as? MainWindow)?.setDividerResize(false) }
    dragStart = nil
    dragMoved = false
    update(animated: false)
    // The panel is already where the drag left it, open or shut: the drag's width is saved.
    app.rightPanel.endDividerDrag()
    app.refreshDisplayedTabs()
  }
}
