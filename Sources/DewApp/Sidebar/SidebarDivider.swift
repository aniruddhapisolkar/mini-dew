import AppKit
import DewCore

/// The docked sidebar's resize divider (ShellChrome.swift's `SidebarResizeDivider`, in AppKit and Core Animation): its hit
/// area is `ShellGeometry.sidebarResizeEdge`, 8 pt across the sidebar's trailing edge, or with the sidebar on the right the
/// column's own gap to the page card (dragging left widens it), less the rows it leaves to the split screen's handle
/// (`sidebarResizeGap`). 50 ms of hover shows a pill under the pointer (easing in over 0.2 s, out over
/// 0.1 s as the pointer leaves); dragging turns it accent and keeps it under the pointer. Dragging resizes the sidebar
/// live with the pointer. Letting go keeps that width, with a spring only for collapse or overshoot.
/// Double-clicking the divider shows or hides the sidebar (fastSnap). The
/// frame-resize pointer over it (none in hidden-desktop tests).
///
/// The pill: 6 × 44 pt with round ends (`RoundedRectangle(cornerRadius: 3)`, continuous) and a soft shadow (black at 18 %,
/// radius 1.5, 0.5 pt down), a little bolder than the split handle's (`SplitHandle`, 4 × 40). On hover it is the
/// background's extreme highlight in dark and black at 30 % in light; while dragging the accent, 1.1 × tall (0.99 ×
/// otherwise), its fill, height and opacity moving on the interactive spring (`animationWrapper(_:value: dragging)`).
/// Its right edge is on the page card's edge, the middle of the hit area, so the card covers none of it (it reaches 2 pt
/// past the hit area onto the sidebar); its center follows the pointer's height (`onContinuousHover`, and a local drag
/// gesture while dragging) with no animation, clamped so the pill at its dragging height stays inside the divider.
@MainActor
final class SidebarDivider: NSView {
  private let app: AppState
  private let pill = StillLayer()
  /// The E2E frame `sidebar.dividerPill` / `sidebar.dividerPill.dragging` on the pill while it shows: a view the pill's
  /// size that takes no clicks.
  private let pillProbe = PillProbe()
  private var showPill = false
  private var dragStart: (width: CGFloat, x: CGFloat)?
  /// The pointer's y in the hit area (top down), hovering or dragging: the pill is centered on it.
  private var pointerY: CGFloat?
  /// Short hover-intent wait before showing the resize pill so crossing between sidebar and page stays calm.
  private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var settlingFromDrag = false
  private var tracking: NSTrackingArea?
  /// The probe's id as last tagged (nil: untagged).
  private var probeID: String?
  /// `PointerStylePolicy.hiddenDesktopTest`: windows kept on their own desktop (background mode or `--dev-space`) set
  /// no pointer style.
  private static let hiddenDesktopTest = TestLaunch.keepsOwnDesktop

  /// The sidebar is on the right: the hit area is its leading edge, and dragging left widens it.
  private var onRight = false
  /// Rows it leaves to the split screen's handle, in its own y (top down), if they meet.
  private var gap: ClosedRange<CGFloat>?

  private static let pillWidth: CGFloat = 6
  private static let pillHeight: CGFloat = 44
  private static let dragScale: CGFloat = 1.1

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    hoverIntent.onChange = { [weak self] on in
      guard let self else { return }
      if on {
        guard !self.isHidden, let window = self.window else {
          self.hoverIntent.reset()
          return
        }
        let windowPoint = AgentHoverPointer.pointer(in: window)
        guard !ModalHoverGate.covers(self, at: windowPoint) else {
          self.hoverIntent.reset()
          return
        }
        if !self.settlingFromDrag {
          let local = self.convert(windowPoint, from: nil)
          guard self.hitRects().contains(where: { $0.contains(local) }) else {
            self.hoverIntent.reset()
            return
          }
        }
      }
      self.setShowPill(on, animation: .easeIn(duration: on ? 0.2 : 0.1))
    }
    pill.bounds = CGRect(x: 0, y: 0, width: Self.pillWidth, height: Self.pillHeight)
    // Half the pill's width, continuous, as the split handle's corner.
    pill.cornerRadius = Self.pillWidth / 2
    pill.cornerCurve = .continuous
    pill.shadowColor = NSColor.black.cgColor
    pill.shadowOpacity = 0.18
    pill.shadowRadius = 1.5
    pill.shadowPath = CGPath(roundedRect: pill.bounds, cornerWidth: Self.pillWidth / 2, cornerHeight: Self.pillWidth / 2, transform: nil)
    pill.opacity = 0
    pill.transform = CATransform3DMakeScale(1, 0.99, 1)
    pill.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull(),
                    "transform": NSNull(), "shadowOffset": NSNull()]
    layer?.addSublayer(pill)
    addSubview(pillProbe)
    // The E2E frame `sidebar.divider`: the hit area.
    ViewAnchors.tag(self, "sidebar.divider")
    // The fills, kept: `place` runs in the window's layout and reads only stored state.
    readFills()
    fillWatch = StateObservation(value: { [weak self] () -> Reads in
      var r = Reads()
      r.add(self?.app.palette.accent)
      r.add(self?.app.palette.background)
      return r
    }, changed: { [weak self] _ in
      self?.readFills()
      self?.paint(animation: nil)
    })
  }

  /// The accent (dragging) and the hover fill: in light black at 30 %, a neutral gray (`highlighted` there darkens the
  /// theme's tint into a color near the accent's); in dark the background `highlighted(.extreme)`, a step well past
  /// the sidebar's color (light gray on any dark theme).
  private var fills: (accent: NSColor, hover: NSColor) = (.clear, .clear)
  private var fillWatch: StateObservation?

  private func readFills() {
    fills = (app.palette.accent, NSColor.dynamic(light: NSColor.black.opacity(0.3), dark: app.palette.background.highlighted(.extreme)))
  }

  private func aligned(_ width: CGFloat) -> CGFloat {
    let scale = window?.backingScaleFactor ?? 1
    return (width * scale).rounded() / scale
  }

  private func endDrag() {
    if app.sidebar.liveResizeWidth != nil { (window as? MainWindow)?.setDividerResize(false) }
    dragStart = nil
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Over `edge` (window coordinates, top down), leaving `gap` (window y) to the split screen's handle.
  func place(edge: CGRect, gap: ClosedRange<CGFloat>?, onRight: Bool) {
    let localGap = gap.map { ($0.lowerBound - edge.minY)...($0.upperBound - edge.minY) }
    // The cursor's rects follow the side and the handle's rows (split screen opening or closing).
    let rectsChanged = self.onRight != onRight || self.gap != localGap || frame.size != edge.size
    frame = edge
    self.gap = localGap
    self.onRight = onRight
    if rectsChanged { window?.invalidateCursorRects(for: self) }
    if tracking == nil { updateTrackingAreas() }
    if (hoverIntent.isHovered || hoverIntent.isActive), dragStart == nil, let window {
      let local = convert(AgentHoverPointer.pointer(in: window), from: nil)
      if !hitRects().contains(where: { $0.contains(local) }) { hoverIntent.setHovering(false) }
    }
    Shadow.setOffset(down: 0.5, on: pill)
    placePill()
    paint(animation: nil)
  }

  /// The pill's center: on the pointer's height (the middle without one), clamped so the pill at its dragging height stays
  /// inside the divider and never across the split screen's handle where it waits in the same gap (it goes to the side
  /// of it the pointer is on); across, its right edge on the hit area's middle (`.position(x: 4 - pillWidth / 2, y:)`),
  /// or on the right its left edge on the card's edge. Never animated (the pointer's moves aren't in a transaction).
  private func placePill() {
    let height = bounds.height
    let half = Self.pillHeight * Self.dragScale / 2
    var y = min(max(pointerY ?? height / 2, half), max(half, height - half))
    if let gap, y > gap.lowerBound - half, y < gap.upperBound + half {
      y = y < (gap.lowerBound + gap.upperBound) / 2 ? gap.lowerBound - half : gap.upperBound + half
    }
    let center = CGPoint(x: onRight ? Self.pillWidth / 2 : 4 - Self.pillWidth / 2, y: y)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    pill.position = center
    CATransaction.commit()
    pillProbe.frame = CGRect(x: center.x - Self.pillWidth / 2, y: center.y - Self.pillHeight / 2, width: Self.pillWidth,
                             height: Self.pillHeight)
  }

  /// The pill's fill and height (dragging or not) on `animation`, and its probe's id.
  private func paint(animation: Animation?) {
    let dragging = dragStart != nil
    let motion = AnimationPolicy.app(animation)
    LayerMotion.replace(pill, "backgroundColor", to: (dragging ? fills.accent : fills.hover).cgColor(in: effectiveAppearance),
                            animation: motion)
    LayerMotion.replace(pill, "transform.scale.y", to: dragging ? Self.dragScale : 0.99, animation: motion)
    tagProbe()
  }

  /// The pill shows (opacity 1) while hovered or dragged, on `animation`.
  private func fade(animation: Animation?) {
    LayerMotion.set(pill, "opacity", to: showPill || dragStart != nil ? 1 : 0, animation: AnimationPolicy.app(animation))
    tagProbe()
  }

  /// The probe is there while `showPill || dragging`, under the dragging id while dragging.
  private func tagProbe() {
    let id: String? = dragStart != nil ? "sidebar.dividerPill.dragging" : showPill ? "sidebar.dividerPill" : nil
    guard id != probeID else { return }
    probeID = id
    ViewAnchors.untag(pillProbe)
    if let id { ViewAnchors.tag(pillProbe, id) }
  }

  private func setShowPill(_ shown: Bool, animation: Animation?) {
    showPill = shown
    fade(animation: animation)
  }

  /// The pointer's y in the hit area, top down.
  private func localY(_ event: NSEvent) -> CGFloat { convert(event.locationInWindow, from: nil).y }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    paint(animation: nil)
  }

  /// Its tracking area goes in as soon as it's in a window, not only when AppKit next resets the window's tracking: the
  /// divider starts hidden (no docked sidebar at the first layout), and shown and placed later it had no area, so it
  /// never heard the pointer (the pill never showed in background runs). An `.inVisibleRect` area follows the view from
  /// then on.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      updateTrackingAreas()
    } else {
      hoverIntent.reset()
      setShowPill(false, animation: nil)
    }
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window, dragStart != nil {
      endDrag()
      app.sidebar.liveResizeWidth = nil
    }
    super.viewWillMove(toWindow: newWindow)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: sidebar-resize
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  /// `onContinuousHover`'s `.active`: the pill follows the pointer, and after `HoverIntentTiming.reaction` it shows
  /// (easing in over 0.2 s).
  private func hovered(_ event: NSEvent) {
    // Over the split screen's handle's rows it isn't the divider's (`SidebarResizeHitShape`): no pill there.
    let point = convert(event.locationInWindow, from: nil)
    guard hitRects().contains(where: { $0.contains(point) }) else { return hoverEnded() }
    pointerY = localY(event)
    placePill()
    hoverIntent.setHovering(true)
  }

  /// `onContinuousHover`'s `.ended`: the pill fades out over 0.1 s (it stays while dragging).
  private func hoverEnded() {
    hoverIntent.setHovering(false)
    if showPill { setShowPill(false, animation: .easeIn(duration: 0.1)) }
  }

  /// Hidden (the sidebar closed or floats: a double click, a release below the narrowest) with the pointer on it: no
  /// longer hovered, so the pill doesn't show on the next docked sidebar's edge before the pointer comes.
  override var isHidden: Bool {
    didSet {
      guard isHidden, showPill || hoverIntent.isPending || hoverIntent.isHovered else { return }
      hoverIntent.reset()
      setShowPill(false, animation: nil)
    }
  }

  // Pointer action: sidebar-resize
  override func mouseEntered(with event: NSEvent) { hovered(event) }
  // Pointer action: sidebar-resize
  override func mouseMoved(with event: NSEvent) { hovered(event) }
  // Pointer action: sidebar-resize
  override func mouseExited(with event: NSEvent) { hoverEnded() }

  override func resetCursorRects() {
    super.resetCursorRects()
    guard !Self.hiddenDesktopTest else { return }
    for rect in hitRects() { addCursorRect(rect, cursor: .frameResize(position: onRight ? .left : .right, directions: .all)) }
  }

  /// The hit area less the handle's rows (`SidebarResizeHitShape`).
  private func hitRects() -> [CGRect] {
    guard let gap else { return [bounds] }
    return [CGRect(x: 0, y: 0, width: bounds.width, height: max(0, gap.lowerBound)),
            CGRect(x: 0, y: gap.upperBound, width: bounds.width, height: max(0, bounds.height - gap.upperBound))]
      .filter { $0.height > 0 }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard hitRects().contains(where: { $0.contains(local) }) else { return nil }
    return super.hitTest(point)
  }

  /// How much a drag `dx` to the right widens the sidebar: as much on the left, as much narrower on the right.
  private func widening(_ dx: CGFloat) -> CGFloat { onRight ? -dx : dx }

  // Pointer action: sidebar-resize
  override func mouseDown(with event: NSEvent) {
    // Pointer action: sidebar-resize
    if event.clickCount == 2 {
      if !app.toggleSidebarFocusIfNeeded() { withAppAnimation(.fastSnap) { app.layout.showLeftPanel.toggle() } }
      return
    }
    dragStart = (app.layout.savedLeftPanelWidth, event.locationInWindow.x)
    // The local drag gesture's first change: the pill under the press.
    pointerY = localY(event)
    placePill()
    paint(animation: .interactiveSpring())
    fade(animation: .interactiveSpring())
  }

  // Pointer action: sidebar-resize
  override func mouseDragged(with event: NSEvent) {
    guard let start = dragStart else { return }
    // While dragging the pill stays under the pointer (no hover comes during a drag).
    pointerY = localY(event)
    placePill()
    let width = aligned(LayoutState.rubberBandedWidth(start.width + widening(event.locationInWindow.x - start.x)))
    // The shell already coalesces writes before AppKit draws. Waiting for a second clock skips drag steps.
    if app.sidebar.liveResizeWidth == nil { (window as? MainWindow)?.setDividerResize(true) }
    if app.sidebar.liveResizeWidth != width { app.sidebar.liveResizeWidth = width }
  }

  // Pointer action: sidebar-resize
  override func mouseUp(with event: NSEvent) {
    guard let start = dragStart else { return }
    // The release is authoritative, including a last move between two display refreshes.
    let proposed = start.width + widening(event.locationInWindow.x - start.x)
    let width = proposed < Metrics.sidebarMinWidth ? 0 : min(Metrics.sidebarMaxWidth, aligned(proposed))
    endDrag()
    var local = convert(event.locationInWindow, from: nil)
    if width > 0 {
      local.x += (onRight ? 1 : -1) * (width - (app.sidebar.liveResizeWidth ?? start.width))
    }
    if !ModalHoverGate.covers(self, at: event.locationInWindow),
       hitRects().contains(where: { $0.contains(local) }) {
      settlingFromDrag = true
      hoverIntent.setHovering(true)
      hoverIntent.activateNow()
      settlingFromDrag = false
      showPill = hoverIntent.isActive
    } else {
      hoverIntent.reset()
      showPill = false
    }
    paint(animation: .interactiveSpring())
    fade(animation: .interactiveSpring())
    // Only spring back from a rubber-banded edge. A normal release should stop at the pointer.
    if width == 0, app.sidebarCollapseEntersFocus {
      // Drop the drag width in the same transaction as the hide, so the saved width never flashes.
      // On the sidebar toggle's curve, as the toggle entering Focus (`toggleSidebarFocusIfNeeded`).
      withFocusModeToggle(.fastSnap) {
        app.sidebar.liveResizeWidth = nil
        _ = app.focus.setFocusMode(true)
      }
    } else if proposed < Metrics.sidebarMinWidth || proposed > Metrics.sidebarMaxWidth {
      withAppAnimation(.interactiveSpring(dampingFraction: 0.5)) {
        app.sidebar.liveResizeWidth = nil
        app.layout.leftPanelWidth = width
      }
    } else {
      app.layout.leftPanelWidth = width
      app.sidebar.liveResizeWidth = nil
    }
  }
}

/// The pill's E2E probe holder: takes no clicks (the divider under it does).
private final class PillProbe: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
