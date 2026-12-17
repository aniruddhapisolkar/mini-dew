import AppKit
import DewCore

/// The strip's Tidy and Clear: the column's own two buttons (`WorkspaceActions.ChipButton`, the broom then Clear, 4 pt
/// apart), read and wired as the column's line is (`WorkspaceActions.tidyClearState`, `wire`): Quick's broom is
/// Organize, no broom in a private workspace, Clear dimmed with nothing to clear, its hover striking through the pills it
/// would close (`StripPill`). They come and go with the pointer on the workspace chip on the column's 0.15 s fade (none
/// under Reduce Motion), held in the chip's grown capsule after its short rule; the row (`StripRow`) says when.
@MainActor
final class StripTidyClear: NSView {
  private let app: AppState
  let broom = WorkspaceActions.ChipButton(kind: .broom)
  let clear = WorkspaceActions.ChipButton(kind: .clear)
  /// Short hover-intent wait before striking through unpinned pills on Clear hover, matching the column (`WorkspaceActions`).
  private let cleanUpHoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
  private var ownsCleanUpHover = false
  private var toolTips: [ToolTip] = []
  private var observation: StateObservation?
  /// Shown now (faded in, or fading in).
  private(set) var revealed = false
  private var hideWork: DispatchWorkItem?
  /// Its width changed (the broom came or went) or Tidy started or finished: the host lays it out again.
  var onChange: (() -> Void)?

  private struct Shown: Equatable {
    var state = WorkspaceActions.TidyClearState()
    var ground = NSColor.clear
    var pinnedSectionSetting = false
    var dragging = false
  }
  private var shown = Shown()
  var state: WorkspaceActions.TidyClearState { shown.state }

  init(app: AppState) {
    self.app = app
    super.init(frame: CGRect(origin: .zero, size: CGSize(width: 80, height: 22)))
    wantsLayer = true
    addSubview(broom)
    addSubview(clear)
    cleanUpHoverIntent.onChange = { [weak self] on in
      guard let self else { return }
      if on {
        guard self.window != nil, !self.isHiddenOrHasHiddenAncestor, self.revealed,
              !self.app.sidebar.isDragging, self.clear.isEnabled else {
          self.cleanUpHoverIntent.reset()
          return
        }
        self.ownsCleanUpHover = true
        if !self.app.sidebar.hoveringCleanUp { self.app.sidebar.hoveringCleanUp = true }
      } else if self.ownsCleanUpHover {
        self.ownsCleanUpHover = false
        if self.app.sidebar.hoveringCleanUp { self.app.sidebar.hoveringCleanUp = false }
      }
    }
    toolTips = WorkspaceActions.wire(broom: broom, clear: clear, app: app, side: .below,
                                     workspace: { [weak app] in app?.currentWorkspace },
                                     tipsShow: { [weak self] in self?.revealed ?? false },
                                     onClearHover: { [weak self] on in self?.cleanUpHoverIntent.setHovering(on) })
    // No hover while a page is dragged or while they're away.
    for button in [broom, clear] {
      button.canHover = { [weak self, weak app] in (self?.revealed ?? false) && !(app?.sidebar.isDragging ?? true) }
    }
    ViewAnchors.tag(self, "strip.tidyClear")
    ViewAnchors.tag(broom, "strip.tidy")
    ViewAnchors.tag(clear, "strip.clear")
    broom.setAccessibilityIdentifier("strip.tidy")
    clear.setAccessibilityIdentifier("strip.clear")
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Tidy and Clear")
    isHidden = true
    layer?.opacity = 0
    shown = read()
    sync(old: nil)
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      let old = self.shown
      self.shown = self.read()
      self.sync(old: old)
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  /// Away (faded out), it takes no pointer.
  override func hitTest(_ point: NSPoint) -> NSView? { revealed ? super.hitTest(point) : nil }
  override func accessibilityChildren() -> [Any]? { revealed ? super.accessibilityChildren() : [] }

  private func read() -> Shown {
    var s = Shown()
    if let ws = app.currentWorkspace { s.state = WorkspaceActions.tidyClearState(app, ws) }
    s.ground = app.palette.background
    s.pinnedSectionSetting = app.preferences.pinnedSectionEnabled
    s.dragging = app.sidebar.isDragging
    return s
  }

  private func sync(old: Shown?) {
    if shown.dragging {
      broom.endHover()
      clear.endHover()
      resetCleanUpHover()
    }
    WorkspaceActions.apply(shown.state, broom: broom, clear: clear)
    WorkspaceActions.label(broom: broom, clear: clear, shown.state, pinnedSectionSetting: shown.pinnedSectionSetting)
    clear.ground = shown.ground
    broom.isHidden = !shown.state.showsBroom
    needsLayout = true
    guard let old else { return }
    if old.state.showsBroom != shown.state.showsBroom || old.state.tidying != shown.state.tidying {
      invalidateIntrinsicContentSize()
      onChange?()
    }
  }

  /// The broom (when it shows), 4 pt, Clear: 22 tall.
  override var intrinsicContentSize: NSSize {
    let clearWidth = clear.intrinsicContentSize.width
    return NSSize(width: (shown.state.showsBroom ? 26 + 4 : 0) + clearWidth, height: 22)
  }

  override func layout() {
    super.layout()
    var x: CGFloat = 0
    if shown.state.showsBroom {
      broom.frame = CGRect(x: 0, y: 0, width: 26, height: bounds.height)
      x = 30
    }
    clear.frame = CGRect(x: x, y: 0, width: clear.intrinsicContentSize.width, height: bounds.height)
    refreshTracking()
  }

  /// Shown again under a still pointer, the buttons' hover areas are made again where they now are (a pair laid out
  /// while hidden never heard the pointer come onto Clear).
  private func refreshTracking() {
    for button in [broom, clear] { button.updateTrackingAreas() }
  }

  override func viewDidHide() {
    super.viewDidHide()
    resetCleanUpHover()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { resetCleanUpHover() }
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    refreshTracking()
  }

  private func resetCleanUpHover() {
    cleanUpHoverIntent.reset()
    if ownsCleanUpHover {
      ownsCleanUpHover = false
      if app.sidebar.hoveringCleanUp { app.sidebar.hoveringCleanUp = false }
    }
  }

  /// The column's hover fade: 0.15 s, none under Reduce Motion or with animations off.
  private static var hoverFade: Animation? {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : AnimationPolicy.app(.easeInOut(duration: 0.15))
  }

  /// Fades in or out (hidden once faded out: no clicks, nothing for VoiceOver).
  func reveal(_ on: Bool) {
    guard on != revealed else { return }
    revealed = on
    if !on {
      broom.endHover()
      clear.endHover()
      resetCleanUpHover()
    }
    for tip in toolTips { tip.showWhenChanged() }
    // A fade back in cancels the pending hide.
    hideWork?.cancel()
    hideWork = nil
    guard let layer else { return }
    let motion = Self.hoverFade
    if on {
      if isHidden {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        CATransaction.commit()
        isHidden = false
      }
      LayerMotion.set(layer, "opacity", to: 1, animation: motion)
    } else {
      LayerMotion.set(layer, "opacity", to: 0, animation: motion)
      guard let motion else {
        isHidden = true
        return
      }
      let hide = DispatchWorkItem { [weak self] in
        guard let self, self.layer?.opacity == 0 else { return }
        self.isHidden = true
      }
      hideWork = hide
      DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration + 0.02, execute: hide)
    }
  }
}
