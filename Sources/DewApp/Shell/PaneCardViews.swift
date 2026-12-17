import AppKit
import DewCore
import DewEngine
import QuartzCore

// The page cards' AppKit and Core Animation views (the cards themselves are PageCard): the engine page's clip
// container, Peek's edges and cut-back mask, the toolbar band's fill, the page-top probe and the presentation cover.

/// A layer cut back behind a Peek: a rounded mask `inset` in on every side of its area (the layer's bounds, or the pane
/// the layer is the top of), closing in and opening out on the Peek's spring in Core Animation, so the render server
/// moves it and the main thread does nothing per frame. Its area isn't moved or resized: the content keeps its place
/// and size. With no inset left the mask goes once the spring has settled, so the layer's own corners clip again, unless
/// it `keepsMask` (a layer whose own corners aren't its area's: the band, the top of its pane).
@MainActor final class PeekCutBackMask {
  private(set) var inset: CGFloat = 0
  var keepsMask = false
  private var area: (CGRect) -> CGRect = { $0 }
  /// The area the mask was last placed on (a resize while it moves: it goes to the new one at once).
  private var placedArea: CGRect?
  /// Bumped on every change: a settle from an earlier close doesn't take off the mask of a later Peek.
  private var generation = 0

  func set(_ inset: CGFloat, cornerRadius: CGFloat, on layer: CALayer, area: @escaping (CGRect) -> CGRect = { $0 }) {
    self.area = area
    let animates = AnimationPolicy.app.enabled
    guard inset != self.inset else {
      if keepsMask, layer.mask == nil { layer.mask = Self.makeMask() }
      if let mask = layer.mask {
        if mask.cornerRadius != cornerRadius { Self.withoutActions { mask.cornerRadius = cornerRadius } }
        // Animations turned off while it moves: where it ends, at once.
        if !animates, mask.animation(forKey: Self.key) != nil {
          mask.removeAnimation(forKey: Self.key)
          if inset == 0, !keepsMask { layer.mask = nil }
        }
      }
      place(on: layer)
      return
    }
    let full = area(layer.bounds)
    let from = layer.mask?.presentation()?.bounds.size ?? layer.mask?.bounds.size
      ?? CGSize(width: full.width - 2 * self.inset, height: full.height - 2 * self.inset)
    self.inset = inset
    generation &+= 1
    let mask = layer.mask ?? Self.makeMask()
    Self.withoutActions {
      mask.cornerRadius = cornerRadius
      mask.frame = full.insetBy(dx: inset, dy: inset)
    }
    placedArea = full
    layer.mask = mask
    mask.removeAnimation(forKey: Self.key)
    guard animates else {
      if inset == 0, !keepsMask { layer.mask = nil }
      return
    }
    // Additive: the spring carries only the difference from where it was, so the area can change under it (the card
    // resizing while a Peek opens) without ending it (`place`).
    let to = mask.bounds.size
    let spring = PeekSpring.animation("bounds.size", from: NSValue(size: CGSize(width: from.width - to.width, height: from.height - to.height)),
                                      to: NSValue(size: .zero))
    spring.isAdditive = true
    mask.add(spring, forKey: Self.key)
    guard inset == 0, !keepsMask else { return }
    let generation = self.generation
    Task { @MainActor [weak self, weak layer, weak mask] in
      try? await Task.sleep(for: .seconds(spring.duration))
      guard let self, self.generation == generation, let layer, layer.mask === mask else { return }
      layer.mask = nil
    }
  }

  /// After the layer's bounds (or its area) change: the mask on the new area at once; a Peek spring under way goes on
  /// from there (it is additive), so a band following its card on every frame doesn't end it.
  func place(on layer: CALayer) {
    guard let mask = layer.mask else { return }
    let full = area(layer.bounds)
    guard full != placedArea else { return }
    placedArea = full
    Self.withoutActions { mask.frame = full.insetBy(dx: inset, dy: inset) }
  }

  private static let key = "dew.peek.cutBack"

  private static func makeMask() -> CALayer {
    let mask = CALayer()
    mask.backgroundColor = NSColor.black.cgColor
    mask.cornerCurve = WindowCorners.layerCurve
    return mask
  }

  private static func withoutActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
  }
}

/// Hears where the main card's fill's right edge is each time it moves (window coordinates): the side card slides
/// beside it.
@MainActor protocol MainCardEdgeListener: AnyObject {
  func mainCardEdge(_ maxX: CGFloat)
}

final class PeekCardEdgesView: NSView {
  struct Look: Equatable {
    var filled: Bool
    var color: CGColor
    var lineWidth: CGFloat
    var glow: CGColor
    var cornerRadius: CGFloat
    var fillBorderColor: CGColor? = nil
    var fillBorderWidth: CGFloat = 0
    var fillBorderOutset: CGFloat = 0
  }

  private let shape = CALayer()
  private var look: Look?
  private var inset: CGFloat = 0
  private var restingHidden = false
  /// Bumped on every change of glow: a fade's end only takes the shadow away if no later change came.
  private var glowGeneration = 0
  private var hideGeneration = 0
  private var fillBorderGeneration = 0
  private var fillBorderDeferred = false
  private static let keys = ["dew.peek.cutBack", "dew.peek.borderColor", "dew.peek.borderWidth", "dew.peek.shadowColor"]
  /// The typing look's own springs (not the Peek's cut-back).
  private static let lookKeys = ["dew.peek.borderColor", "dew.peek.borderWidth", "dew.peek.shadowColor"]

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    shape.cornerCurve = WindowCorners.layerCurve
    shape.shadowOffset = .zero
    shape.shadowRadius = 4
    shape.shadowOpacity = 0
    layer?.addSublayer(shape)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Who hears where its right edge is (the main card's fill, for the side card's slide).
  weak var edgeReport: (any MainCardEdgeListener)?

  private func shapeFrame(for look: Look?, inset: CGFloat) -> CGRect {
    if let look, look.filled, look.fillBorderWidth > 0, look.fillBorderOutset > 0, inset == 0,
       !fillBorderDeferred, bounds.width > 0, bounds.height > 0 {
      return bounds.insetBy(dx: -look.fillBorderOutset, dy: -look.fillBorderOutset)
    }
    return bounds.insetBy(dx: inset, dy: inset)
  }

  override func layout() {
    super.layout()
    edgeReport?.mainCardEdge(convert(bounds, to: nil).maxX)
    let currentFrame = shapeFrame(for: look, inset: inset)
    guard shape.frame != currentFrame else { return }
    // A resize while it moves: the new size at once.
    shape.removeAnimation(forKey: "dew.peek.cutBack")
    if fillBorderDeferred {
      fillBorderDeferred = false
      fillBorderGeneration &+= 1
      if let look, look.filled { Self.withoutActions { self.shape.borderWidth = look.fillBorderWidth } }
    }
    let frame = shapeFrame(for: look, inset: inset)
    Self.withoutActions { self.shape.frame = frame }
  }

  /// The typing look (the outline's width and glow) eases in and out on the spring only when the person pressed a key,
  /// clicked or scrolled in the last second (`PageComebacks.lastInputAt`, which also counts a second as the person's): a
  /// field focused by their own hand, or left when their Enter navigates. A page moving the focus by script (autofocus,
  /// an editor, a test suite: Speedometer does it constantly) gets the look at once. A spring redraws the window on every
  /// frame while it runs, beside the page's own frames: about 1.3 Speedometer points on the M4 (measured
  /// 13 Nov 2026). Other changes of the outline (the appearance's color) ease as before.
  /// `DEW_SHELL_TYPING_SPRING_ALWAYS=1` brings back the spring on every change, for measuring.
  static let lookSpringAfterInput: TimeInterval = 1.0
  private static let springAlways = ProcessInfo.processInfo.environment["DEW_SHELL_TYPING_SPRING_ALWAYS"] != nil
  static var personJustActed: Bool {
    springAlways || ProcessInfo.processInfo.systemUptime - PageComebacks.lastInputAt < lookSpringAfterInput
  }

  func show(_ new: Look, inset newInset: CGFloat, restingHidden newRestingHidden: Bool = false) {
    let animates = AnimationPolicy.app.enabled
    let wasHidden = isHidden
    restingHidden = newRestingHidden
    // Animations turned off while something moves: where it ends, at once.
    if !animates, shape.animationKeys()?.isEmpty == false || fillBorderDeferred {
      for key in Self.keys { shape.removeAnimation(forKey: key) }
      glowGeneration &+= 1
      if fillBorderDeferred {
        fillBorderDeferred = false
        fillBorderGeneration &+= 1
        if let look, look.filled {
          Self.withoutActions {
            self.shape.borderWidth = look.fillBorderWidth
            let frame = self.shapeFrame(for: look, inset: self.inset)
            if self.shape.frame != frame { self.shape.frame = frame }
          }
        }
      }
      if let look, !look.filled, look.glow.alpha == 0 { Self.withoutActions { self.shape.shadowOpacity = 0 } }
    }
    var startedAnimationDuration: CFTimeInterval = 0
    var deferFillBorder = false
    if new != look {
      let old = look
      look = new
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shape.cornerRadius = new.cornerRadius
      if new.filled {
        fillBorderGeneration &+= 1
        deferFillBorder = animates && old?.fillBorderWidth == 0 && new.fillBorderWidth > 0
          && newInset == 0 && newInset != inset && bounds.width > 0
        fillBorderDeferred = deferFillBorder
        shape.backgroundColor = new.color
        shape.borderColor = new.fillBorderColor
        shape.borderWidth = deferFillBorder ? 0 : new.fillBorderWidth
        shape.shadowOpacity = 0
        if newInset == inset {
          let frame = shapeFrame(for: new, inset: newInset)
          if shape.frame != frame { shape.frame = frame }
        }
      } else {
        // Each change from what shows now, on the spring, when the person caused it; at once otherwise, any spring still
        // running from an earlier change ending where the new look is.
        var glowFades = false
        // The typing look itself: the width, or the glow coming or going (its color follows the appearance, which eases).
        let typingLookChanges = old.map { $0.lineWidth != new.lineWidth || ($0.glow.alpha > 0) != (new.glow.alpha > 0) } ?? false
        let staysHidden = wasHidden && restingHidden
        let eases = animates && !staysHidden && (!typingLookChanges || Self.personJustActed)
        if !eases, shape.animationKeys()?.isEmpty == false {
          for key in Self.lookKeys { shape.removeAnimation(forKey: key) }
        }
        if eases, let old, !old.filled {
          let shown = shape.presentation() ?? shape
          if old.color != new.color {
            ease("borderColor", from: shown.borderColor, to: new.color)
            startedAnimationDuration = max(startedAnimationDuration, PeekSpring.animation("borderColor", from: nil, to: new.color).duration)
          }
          if old.lineWidth != new.lineWidth {
            ease("borderWidth", from: shown.borderWidth, to: new.lineWidth)
            startedAnimationDuration = max(startedAnimationDuration, PeekSpring.animation("borderWidth", from: nil, to: new.lineWidth).duration)
          }
          if old.glow != new.glow {
            ease("shadowColor", from: shown.shadowColor, to: new.glow)
            startedAnimationDuration = max(startedAnimationDuration, PeekSpring.animation("shadowColor", from: nil, to: new.glow).duration)
            glowFades = old.glow.alpha > 0
          }
        }
        if old?.glow != new.glow { glowGeneration &+= 1 }
        shape.borderColor = new.color
        shape.borderWidth = new.lineWidth
        Self.lastOutlineWidth = new.lineWidth
        shape.shadowColor = new.glow
        // No glow: no shadow pass at all, once a fading one is out.
        if new.glow.alpha > 0 || glowFades {
          shape.shadowOpacity = 1
        } else {
          shape.shadowOpacity = 0
        }
        if glowFades, new.glow.alpha == 0 {
          let duration = PeekSpring.animation("shadowColor", from: nil, to: new.glow).duration
          let generation = glowGeneration
          Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, self.glowGeneration == generation else { return }
            Self.withoutActions { self.shape.shadowOpacity = 0 }
          }
        }
      }
      CATransaction.commit()
    }
    if newInset != inset {
      let from = (shape.presentation() ?? shape).bounds
      inset = newInset
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      shape.frame = shapeFrame(for: look, inset: inset)
      CATransaction.commit()
      shape.removeAnimation(forKey: "dew.peek.cutBack")
      // Never laid out yet (it just appeared): where it is, with nothing to close in from.
      if animates, bounds.width > 0, from.width > 0 {
        let anim = PeekSpring.animation("bounds", from: NSValue(rect: from), to: NSValue(rect: shape.bounds))
        shape.add(anim, forKey: "dew.peek.cutBack")
        startedAnimationDuration = max(startedAnimationDuration, anim.duration)
      }
      if deferFillBorder, let targetLook = look {
        let generation = fillBorderGeneration
        let duration = startedAnimationDuration
        Task { @MainActor [weak self] in
          if duration > 0 { try? await Task.sleep(for: .seconds(duration)) }
          guard let self, self.fillBorderGeneration == generation, self.inset == 0,
                let current = self.look, current.filled, current.fillBorderWidth == targetLook.fillBorderWidth else { return }
          self.fillBorderDeferred = false
          Self.withoutActions {
            self.shape.borderWidth = current.fillBorderWidth
            let frame = self.shapeFrame(for: current, inset: 0)
            if self.shape.frame != frame { self.shape.frame = frame }
          }
        }
      }
    }
    if !new.filled {
      if !restingHidden {
        hideGeneration &+= 1
        if isHidden { isHidden = false }
      } else if startedAnimationDuration > 0 {
        if isHidden { isHidden = false }
        hideGeneration &+= 1
        let generation = hideGeneration
        let duration = startedAnimationDuration
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(duration))
          guard let self, self.hideGeneration == generation, self.restingHidden else { return }
          self.isHidden = true
        }
      } else if shape.animationKeys()?.isEmpty != false {
        hideGeneration &+= 1
        if !isHidden { isHidden = true }
      }
    } else if isHidden {
      isHidden = false
    }
  }

  private func ease(_ keyPath: String, from: Any?, to: Any) {
    shape.add(PeekSpring.animation(keyPath, from: from, to: to), forKey: "dew.peek.\(keyPath)")
    if keyPath == "borderWidth" { Self.lookSpringsStarted += 1 }
  }

  /// The typing look's springs started so far, and the outline width last set (E2E: a field focused by the page's script
  /// starts none and gets its look at once).
  static var lookSpringsStarted = 0
  static var lastOutlineWidth: CGFloat = 0

  private static func withoutActions(_ body: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    body()
    CATransaction.commit()
  }
}

/// A soft accent glow cast by the card's rounded shape, under the page: as typing starts (the person's own key, click or
/// scroll, `TypingHalo.pulses`) its opacity rises and fades in about a quarter second (`designedDuration`), in Core Animation; nothing is
/// drawn over the page and nothing stays: at rest its opacity is 0, so no shadow pass runs (the held ring's glow was drawn
/// on every frame while lit, and WindowServer redid the glass behind it).
final class TypingHaloView: NSView {
  private let glow = CALayer()
  /// The tab shown and whether its field had the focus, at the last update: a pulse needs the focus to rise in the same
  /// tab (a switch of tab, or of split pane, only resets this).
  private var tabID: UUID?
  private var wasFocused = false
  private var focusLostAt: TimeInterval = -.infinity
  private var pulseEndsAt: TimeInterval = 0
  private var cornerRadius: CGFloat = 0
  private var inset: CGFloat = 0
  private var avoid: CGRect?
  /// Designed length; it plays at the app's (`Motion`, × 0.75 today: about 225 ms).
  static let designedDuration: Double = 0.3
  /// The glow's strength by the theme's tone (`TypingHaloLook`): a change only sets it, nothing animates.
  private var look = TypingHaloLook.soft
  /// Pulses started so far (E2E: one for the person's click into a field, none for a field focused by the page).
  static var pulsesStarted = 0

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    glow.shadowOffset = .zero
    glow.shadowRadius = look.blur
    glow.shadowOpacity = 0
    layer?.addSublayer(glow)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    place()
  }

  func update(tabID: UUID?, shows: Bool, fieldFocused: Bool, color: CGColor, look: TypingHaloLook, cornerRadius: CGFloat,
              inset: CGFloat, avoid: CGRect?) {
    if cornerRadius != self.cornerRadius || inset != self.inset || avoid != self.avoid || look != self.look {
      self.cornerRadius = cornerRadius
      self.inset = inset
      self.avoid = avoid
      self.look = look
      place()
    }
    let now = ProcessInfo.processInfo.systemUptime
    let sameTab = tabID == self.tabID
    if sameTab, wasFocused, !fieldFocused { focusLostAt = now }
    let pulses = TypingHalo.pulses(focusRose: sameTab && fieldFocused && !wasFocused, shows: shows,
                                   personJustActed: PeekCardEdgesView.personJustActed,
                                   animationsAllowed: AnimationPolicy.app.enabled, reduceMotion: Motion.reduceMotion,
                                   sinceFocusLost: now - focusLostAt, pulseRunning: now < pulseEndsAt)
    self.tabID = tabID
    wasFocused = fieldFocused
    guard pulses else { return }
    Self.pulsesStarted += 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    glow.shadowColor = color
    CATransaction.commit()
    let pulse = Self.pulse(peak: look.peakOpacity)
    pulseEndsAt = now + pulse.duration
    glow.add(pulse, forKey: Self.key)
  }

  private static let key = "dew.typing.halo"

  private static func pulse(peak peakOpacity: Float) -> CAKeyframeAnimation {
    let pulse = CAKeyframeAnimation(keyPath: "shadowOpacity")
    pulse.values = [0, peakOpacity, 0]
    pulse.keyTimes = [0, 0.3, 1]
    pulse.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeIn)]
    pulse.duration = Motion.duration(designedDuration)
    return pulse
  }


  private func place() {
    let frame = bounds.insetBy(dx: inset, dy: inset)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    glow.frame = frame
    glow.shadowRadius = look.blur
    // The glow's shape: the card's, `look.spread` wider on every side (the strong look, on a light theme).
    let radius = min(cornerRadius, frame.width / 2, frame.height / 2) + look.spread
    glow.shadowPath = frame.width > 0 && frame.height > 0
      ? CGPath(roundedRect: CGRect(origin: .zero, size: frame.size).insetBy(dx: -look.spread, dy: -look.spread),
               cornerWidth: max(0, radius), cornerHeight: max(0, radius), transform: nil)
      : nil
    // Split screen: the glow cut out over the other card (even-odd: everything around, less that card), so it never falls
    // on the other page. Only then: a single page has no mask, and no offscreen pass for it.
    if let avoid, frame.width > 0 {
      let mask = (glow.mask as? CAShapeLayer) ?? CAShapeLayer()
      let path = CGMutablePath()
      let reach = 4 * look.blur
      path.addRect(CGRect(origin: .zero, size: frame.size).insetBy(dx: -reach, dy: -reach))
      let other = avoid.offsetBy(dx: -frame.minX, dy: -frame.minY)
      let otherRadius = min(cornerRadius, other.width / 2, other.height / 2)
      path.addPath(CGPath(roundedRect: other, cornerWidth: max(0, otherRadius), cornerHeight: max(0, otherRadius), transform: nil))
      mask.fillRule = .evenOdd
      mask.frame = CGRect(origin: .zero, size: frame.size)
      mask.path = path
      glow.mask = mask
    } else {
      glow.mask = nil
    }
    CATransaction.commit()
  }
}

/// Clip container for browser views (layer-clipped so Chromium's compositor layers are rounded too). Holds exactly the
/// browser being shown: other pages are removed from the container (never hidden via `isHidden` — the engine owns
/// visibility through `setVisible`, and a view outside any window lets Chromium throttle it).
final class BrowserContainerView: NSView, BrowserPaneSizing, PreFirstLoadCoverHiding {
  /// Optional hook for AppKit panes (`PageCard`) to dismiss their pre-paint cover synchronously on first load.
  var onHidePreFirstLoadCover: (@MainActor (UUID) -> Void)?

  /// The page's size in the layout `show` was given: where its container's motion (a spring, its last frames a fraction
  /// of a point off) ends.
  var layoutPageSize: CGSize { pageSize(in: targetSize ?? bounds.size) }

  var currentPageSize: CGSize {
    CGSize(width: max(0, bounds.width - pageInsets.left - pageInsets.right),
           height: max(0, bounds.height - pageInsets.top - pageInsets.bottom))
  }

  func hidePreFirstLoadCover(for tabID: UUID) {
    onHidePreFirstLoadCover?(tabID)
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = WindowCorners.layerCurve
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The page's edges relative to this container's edges (negative = past them: under a floating top bar).
  /// Kept relative so the page follows the container while its frame animates: `show` comes once, and a page framed
  /// for the final layout sat at its end size inside a still-moving container (leaving focus mode flickered
  /// the right side, shrank the page, then resized it).
  private var pageInsets = NSEdgeInsets()
  /// The container's size in the layout `show` was given (where an animation of its frame ends).
  private var targetSize: CGSize?
  /// The page's size while the container moves: resizing a Chromium page holds the window's frames until the page has
  /// drawn at the new size, so a page resized on every animation frame froze sidebar / focus mode / split animations
  /// (~0.28 s on real pages) and halved live resize's frame rate. While the container animates the page keeps
  /// the larger of its size and its end size and only the clip moves: no
  /// blank strip, one resize at each end. Through a live resize it grows ahead of the window and follows it at most
  /// every `liveResizeInterval`.
  private var heldSize: CGSize?
  private var lastResize: TimeInterval = 0
  private var attachedFresh = false
  /// The last `show` came with an animation: a direct change (a divider step) needs no hold.
  private var holdsThroughAnimation = false
  private var settleTimer: Timer?
  /// True while the current `inLiveResize` came from pointer tracking (dragging a window edge/corner), false for
  /// system-animated window tiling (`Window → Fill` / `Center` / `Move & Resize`), where AppKit drives `setFrameSize`
  /// in the default run-loop mode and delays `viewDidEndLiveResize` by ~300–370 ms after the final frame.
  private var pointerLiveResize = false
  /// A page blocked on its alert, confirm or prompt keeps its size (`keepPageSize`): that page, its size, and whether
  /// it's still blocked (let go, it keeps the size until its pane has moved back).
  private weak var keptPage: NSView?
  private var keptSize: CGSize?
  /// How far its right edge was from the pane's when it was kept: it stays that far while kept.
  private var keptRightGap: CGFloat = 0
  private var keepsKeptSize = false
  static let liveResizeInterval: TimeInterval = 0.1
  /// How long a system-animated live resize (Fill / Center / tile) waits after the last frame step before snapping the
  /// held page to the container's exact size (steps arrive every ~8–21 ms; 65 ms absorbs multiple dropped frames on a
  /// busy 60 Hz Mac while still avoiding AppKit's ~300–370 ms delayed `viewDidEndLiveResize`).
  static let systemLiveResizeSettleInterval: TimeInterval = 0.065
  /// How far ahead of the window the page grows during a live resize (points).
  static let liveResizeSlack: CGFloat = 120
  /// Fallback cadence and settle delay for divider drags on non-Chromium views (e.g. WebKit / test stubs).
  static let dividerFallbackResizeInterval: TimeInterval = 1.0 / 60.0
  static let dividerFallbackSettleInterval: TimeInterval = 0.05
  /// Maximum clipped overhang (points) while shrinking during a divider drag before forcing an exact fit, so
  /// right-aligned page controls stay visible and release never snaps by a large jump.
  static let dividerMaxOverhang = DewDividerMaxOverhang
  /// Page currently registered for frame-synchronized divider resizing (`DewBrowser.setDividerResizeActive`).
  private weak var dividerResizePage: NSView?
  private var dividerResizeManaged = false
  /// `DEW_PANE_ATTACH_OLD=1` (read once at launch): a page from elsewhere joins the container first and is framed after,
  /// as before (the engine then syncs its page at window entry with the frame it brought). Kill switch for `show`.
  static let attachesBeforeFraming = ProcessInfo.processInfo.environment["DEW_PANE_ATTACH_OLD"] == "1"
  /// `DEW_PANE_TOP_SEED_ALWAYS=1` (read once at launch): a page attached here starts at the probe's top whenever that
  /// differs from the layout's, as before, even on a plain switch (it was then shown taller and resized a turn later).
  /// Kill switch for `show`'s seed. Also on with `DEW_PANE_ATTACH_OLD=1`: this change is only run on top of the framing
  /// before attach, never without it (one switch off = every later one in the lane off).
  static let seedsTopAlways = ProcessInfo.processInfo.environment["DEW_PANE_TOP_SEED_ALWAYS"] == "1" || attachesBeforeFraming

  /// - Parameters:
  ///   - frame: the page's frame for the container's final size.
  ///   - containerSize: that final size (defaults to the frame filling the container).
  ///   - animated: the container animates to that size (the page is held meanwhile); else the page just fits.
  ///   - inAnimatedUpdate: shown a turn after an animated update (a browser made then): the top may move, so a page
  ///     attached now starts at the probe's top, but without `animated`'s hold.
  /// Told when a page view attaches to or detaches from this container (`hasShownView` flips).
  var onAttachmentChanged: (() -> Void)?
  var hasShownView: Bool { !subviews.isEmpty }
  /// Posted (object: the container) as a page attaches to or detaches from any container, or another page takes the
  /// place of the one shown: a page moving between windows (`MiniWindowVideoGlassWatch`).
  static let attachmentDidChange = Notification.Name("BrowserContainerView.attachmentDidChange")

  private func attachmentChanged() {
    onAttachmentChanged?()
    NotificationCenter.default.post(name: Self.attachmentDidChange, object: self)
  }

  func show(_ browserView: NSView?, frame: CGRect, containerSize: CGSize? = nil, animated: Bool = false, inAnimatedUpdate: Bool = false) {
    let hadShown = hasShownView, hadView = subviews.first
    defer {
      if hasShownView != hadShown {
        attachmentChanged()
      } else if subviews.first !== hadView {
        // Another page in place of the one shown: no flip, but a page left and another came.
        NotificationCenter.default.post(name: Self.attachmentDidChange, object: self)
      }
    }
    for sub in subviews where sub !== browserView {
      if dividerResizePage === sub { endDividerResize(place: false) }
      sub.removeFromSuperview()
    }
    guard let browserView else {
      endDividerResize(place: false)
      liveTop = nil
      attachedMidMotion = false
      dropKeptSize()
      return
    }
    let wasHere = browserView.superview === self
    // A page from elsewhere (another workspace's pane, a mini-window) is framed before it joins: the engine syncs the
    // page's surface as it enters the window, there and then, and the frame it brought (its last pane's) was one more
    // resize a turn later, which holds the window's frames until the page has drawn again. Added at the end of `show`.
    var framedBeforeAttach: NSView?
    if browserView.superview !== self {
      browserView.removeFromSuperview()
      if Self.attachesBeforeFraming { addSubview(browserView) } else { framedBeforeAttach = browserView }
      if ShellPerfCounters.enabled { ShellPerfCounters.browserAttaches += 1; ShellPerfCounters.touch() }
      // Its frame is from where it was before (another pane, a mini-window): not a size to keep.
      heldSize = nil
      attachedFresh = true
      dropKeptSize()
    }
    browserView.autoresizingMask = []
    let container = containerSize ?? CGSize(width: frame.maxX, height: frame.maxY)
    // An animated new top: the page stays where it is until the probe's first frame moves it (it was framed at the end
    // top here, a turn before the probe's frames began: a 40 pt jump on the first frames of focus mode and split
    // screen).
    // A page attached now starts where the probe stands, not at a frame it brought from another host, but only
    // while that top moves (an animated update, or the probe moved within 0.1 s): on a plain switch to a layout with
    // another top, the probe's height is the old layout's until it is laid out, and starting there showed the page taller
    // than its card (`reach`, rounded up) and resized it a turn later (the settle pass), which held the window's frames
    // until the page had drawn again. A page shown on a switch is resized at most once, at attach.
    // Focus mode, split and Peek motions keep the hold: they are animated, or the probe is moving.
    let topMovesNow = animated || inAnimatedUpdate || topLink?.isMoving == true
    if !wasHere, ShellPerfCounters.enabled, let top = topLink?.top, abs(frame.minY - top) > 0.5 {
      ShellPerfCounters.attachesAtOtherTop += 1
      ShellPerfCounters.touch()
    }
    if !wasHere, !topMovesNow, !Self.seedsTopAlways, liveTop != nil {
      // Left from the page before (its motion's settle pass hadn't run): not a motion this page joins.
      liveTop = nil
    }
    if let link = topLink, liveTop == nil {
      if wasHere, animated, abs(frame.minY - browserView.frame.minY) > 0.5 {
        liveTop = browserView.frame.minY
      } else if !wasHere, let top = link.top, abs(frame.minY - top) > 0.5, topMovesNow || Self.seedsTopAlways {
        liveTop = top
      }
    }
    // A direct change once the top has arrived (a window resize, a divider step), or one that sets another top itself
    // (the motion replaced by a layout without animation): the motion is over, the page fits now rather than at the
    // settle pass. A re-show without animation to the same moving top keeps it.
    if !animated, wasHere, let top = liveTop, top == frame.minY || abs(frame.minY - pageInsets.top) > 0.5 {
      liveTop = nil
      attachedMidMotion = false
      heldSize = nil
    }
    // A page attached while the top moves, seeded here or by the page before it, reaches down to the bottom (`reach`);
    // set afresh for each page.
    if !wasHere { attachedMidMotion = topLink != nil && liveTop != nil }
    pageInsets = NSEdgeInsets(top: frame.minY, left: frame.minX, bottom: container.height - frame.maxY, right: container.width - frame.maxX)
    // A re-show with the same target mid-animation (the browser created a turn later, an observation re-run) isn't the
    // end of the animation: it keeps the hold.
    if animated || targetSize != container { holdsThroughAnimation = animated }
    targetSize = container
    placePage(page: framedBeforeAttach)
    // At the frame `placePage` gives it now: nothing left to write once it is here.
    if let framedBeforeAttach { addSubview(framedBeforeAttach) }
  }

  /// True when the active live resize is driven by pointer tracking on this window (real corner/edge drag or synthetic
  /// mouse-drag events targeted at this window), false for system-animated tiling (`Window → Fill` / `Center` / tile)
  /// or unrelated/stale events from menu tracking or another window.
  private func isPointerLiveResizeNow() -> Bool {
    guard let window else { return false }
    if RunLoop.current.currentMode == .eventTracking {
      return NSApp.currentEvent?.window === window
    }
    if let event = NSApp.currentEvent, event.window === window,
       event.type == .leftMouseDown || event.type == .leftMouseDragged {
      return NSEvent.pressedMouseButtons != 0 || abs(ProcessInfo.processInfo.systemUptime - event.timestamp) < 0.05
    }
    return false
  }

  static func settleDelay(inLiveResize: Bool, usesLongLiveResizeSettle: Bool) -> TimeInterval {
    guard inLiveResize else { return 0.4 }
    return usesLongLiveResizeSettle ? 0.6 : systemLiveResizeSettleInterval
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    if inLiveResize, !pointerLiveResize, isPointerLiveResizeNow() {
      pointerLiveResize = true
    }
    placePage()
    if let layer { cutBackMask.place(on: layer) }
  }

  /// How far the page is cut back behind a Peek, on every side (a mask): it stays where it is, at its size.
  private let cutBackMask = PeekCutBackMask()

  /// Cuts the page back by `inset` on every side on the Peek's spring (`PeekSpring`), or brings its edges back (0).
  func cutBack(by inset: CGFloat, cornerRadius: CGFloat) {
    guard let layer else { return }
    cutBackMask.set(inset, cornerRadius: cornerRadius, on: layer)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window { endDividerResize(place: false) }
    super.viewWillMove(toWindow: newWindow)
  }

  private func endDividerResize(place: Bool = true) {
    if let active = dividerResizePage {
      dividerResizePage = nil
      if dividerResizeManaged {
        dividerResizeManaged = false
        _ = DewBrowser.setDividerResize(false, for: active, onReady: nil)
      }
    } else {
      dividerResizeManaged = false
    }
    if place { placePage() }
  }

  override func viewWillStartLiveResize() {
    super.viewWillStartLiveResize()
    pointerLiveResize = isPointerLiveResizeNow()
  }

  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    pointerLiveResize = false
    placePage()
  }

  private func pageSize(in container: CGSize) -> CGSize {
    CGSize(width: max(0, container.width - pageInsets.left - pageInsets.right),
           height: max(0, container.height - pageInsets.top - pageInsets.bottom))
  }

  /// A page blocked on its alert, confirm or prompt (`PageCards`) can't lay out until it's answered, and then lays out
  /// first at whatever size it was given meanwhile: grown with its pane for the card, it showed the give-back at the wide
  /// width, then its own. So it keeps its size while the card is up and, let go
  /// (`fill` nil), until its pane has moved back; past it the pane shows `fill`, the color the page's view shows where
  /// the page hasn't drawn, as a page grown before it has drawn shows.
  func keepPageSize(of page: NSView, fill: CGColor?) {
    if let fill {
      if keptPage !== page || keptSize == nil {
        keptPage = page
        keptSize = page.frame.size
        keptRightGap = bounds.width - page.frame.maxX
      }
      keepsKeptSize = true
      layer?.backgroundColor = fill
      // Placed now, held to the right, before the pane moves (the AppKit app moves it with Core Animation, and only the
      // children it autoresizes go with it).
      placePage()
    } else if keptPage === page, keepsKeptSize {
      keepsKeptSize = false
      // Placed again: a pane that already fits it lets it go now; one moving back, once it's there.
      placePage()
    }
  }

  /// The page here changed (another page, none, or it came back from elsewhere): what was kept for it here is over (it
  /// may have been answered elsewhere, or gone); a page still blocked fits its pane.
  private func dropKeptSize() {
    keptPage = nil
    keptSize = nil
    keepsKeptSize = false
    layer?.backgroundColor = nil
  }

  /// Frames the page from the container's current bounds (flipped: y from the top).
  /// - Parameter pending: a page `show` frames before adding it; else the page here.
  private func placePage(settled: Bool = false, page pending: NSView? = nil) {
    // Settled: the probe stood still for the timer's while (or never moved), so the top is where the layout says;
    // cleared first, so this pass ends the hold (else it armed one more timer), with no page here too.
    if settled {
      liveTop = nil
      attachedMidMotion = false
    }
    guard let page = pending ?? subviews.first else { return }
    // A spring's last frames wobble within half a point of its end: the page fits the end (each sub-point refit was a
    // page resize, several per sidebar toggle).
    let atTarget = targetSize.map { abs($0.width - bounds.width) < 0.5 && abs($0.height - bounds.height) < 0.5 } ?? true
    let main = window as? MainWindow
    let divider = !inLiveResize && main?.isResizingDivider == true
    if !divider, dividerResizePage != nil { endDividerResize(place: false) }
    let live = inLiveResize || divider
    let wobble = !settled && holdsThroughAnimation && !live && targetSize != nil && atTarget
    let exact = pageSize(in: bounds.size)
    let fit = wobble ? pageSize(in: targetSize ?? bounds.size) : exact
    let current = attachedFresh ? fit : page.frame.size
    attachedFresh = false
    var size = fit
    if !settled, let grown = (window as? MainWindow)?.growthPageSize(exact, held: current) {
      // The window moves to its frame (the card giving way; AppKit counts its animated frames as a live resize): the page
      // takes the size it ends at from the first step, and only the clip moves. Resized at each step, it held the window's
      // frames until it had drawn at every size.
      size = grown
    } else if !settled, inLiveResize {
      let held = heldSize ?? current
      let ahead = CGSize(width: fit.width + Self.liveResizeSlack, height: fit.height + Self.liveResizeSlack)
      let recent = ProcessInfo.processInfo.systemUptime - lastResize < Self.liveResizeInterval
      if fit.width > held.width || fit.height > held.height {
        // The window outgrew it (the card would show a strip it doesn't cover): at once, ahead of the window both ways.
        size = CGSize(width: max(held.width, ahead.width), height: max(held.height, ahead.height))
      } else if recent || held.width - fit.width <= 2 * Self.liveResizeSlack && held.height - fit.height <= 2 * Self.liveResizeSlack {
        size = held
      } else {
        // Well past the shrinking window: it follows, still ahead of it (a step back needs no resize).
        size = ahead
      }
    } else if !settled, divider {
      main?.onDividerRelease(self) { $0.endDividerResize() }
      if dividerResizePage !== page {
        endDividerResize(place: false)
        dividerResizePage = page
        dividerResizeManaged = DewBrowser.setDividerResize(true, for: page) { [weak self] in
          MainActor.assumeIsolated { self?.placePage() }
        }
      }
      let held = heldSize ?? current
      if fit.width > held.width || fit.height > held.height {
        // Growing: use exact container geometry so the opaque host view covers the card with zero gap and no 120 pt
        // overshoot clipping; DewBrowser synchronizes Chromium resizes to rendered frames.
        size = fit
      } else if fit.width < held.width || fit.height < held.height {
        // Shrinking: clip the wider page while Chromium finishes the in-flight frame, then refit exact when ready
        // (or immediately if the clip would exceed `dividerMaxOverhang` so trailing controls never disappear).
        let overhangExceeded = held.width - fit.width >= Self.dividerMaxOverhang || held.height - fit.height >= Self.dividerMaxOverhang
        let ready = overhangExceeded || (dividerResizeManaged
          ? DewBrowser.canApplyDividerResize(for: page, size: fit)
          : ProcessInfo.processInfo.systemUptime - lastResize >= Self.dividerFallbackResizeInterval)
        size = ready ? fit : held
      } else {
        size = held
      }
    } else if !settled, (!atTarget && holdsThroughAnimation) || topMoving {
      let end = targetSize.map { pageSize(in: $0) } ?? fit
      let held = heldSize ?? current
      // From where its top is now down to the container's bottom: a page attached while the top moves (another tab, a
      // browser made a turn later) is no shorter than that. Only that page: one that was here keeps its held size
      // (following the top, it was resized near the end of a motion).
      let reach = attachedMidMotion ? max(0, bounds.height - (liveTop ?? pageInsets.top) - pageInsets.bottom) : 0
      // Both held, the width too, whatever the last update's animation: a later update without one (a second pass of the
      // same change) fitted the width to the card's on its way, three resizes in a sidebar slide. A direct
      // resize while the top still moves fits once the top has arrived (`slidePageTop`).
      let width = max(held.width, end.width, fit.width)
      let height = max(held.height, end.height, fit.height, reach)
      // A page attached mid-motion, held in whole points: at a fractional size (`reach`, its first width) it was left a
      // point too tall once fitted, a point more with each such attach. Only that page: rounding one that was
      // here would resize it as the motion starts.
      size = attachedMidMotion ? CGSize(width: width.rounded(.up), height: height.rounded(.up)) : CGSize(width: width, height: height)
    }
    // A page kept at its size (`keepPageSize`). Blocked, it never grows (a pane shrinking past it, the person's own resize,
    // takes it down with it). Let go, it's kept until the size it would have now is its own (a give-back ended, past its spring's wobble; the
    // AppKit app's shrink hold keeps that size wide until its pane is back) or the pane has stood still (the settle pass).
    var keeps = false
    var keptNow = false
    if let kept = keptSize, keptPage === page {
      if keepsKeptSize {
        size = CGSize(width: min(size.width, kept.width), height: min(size.height, kept.height))
        keptSize = size
        keeps = true
        keptNow = true
      } else if !settled, abs(size.width - kept.width) > 0.01 || abs(size.height - kept.height) > 0.01 {
        size = kept
        keptNow = true
      }
    }
    if !keptNow, keptSize != nil {
      keptSize = nil
      keptPage = nil
      layer?.backgroundColor = nil
    }
    // Sized to the end while the card is a fraction of a point off it: fitted exactly once the card stands still.
    if size == exact || keeps, liveTop == nil {
      heldSize = nil
      settleTimer?.invalidate()
      settleTimer = nil
    } else if divider, dividerResizeManaged {
      // DewBrowser calls `onReady` once the in-flight rendered frame and cooldown complete, and `onDividerRelease`
      // flushes immediately on release (no 0.6 s pause snap).
      heldSize = size
      settleTimer?.invalidate()
      settleTimer = nil
    } else {
      heldSize = size
      // An animation's last frame can stop short of the layout's size (rounding) and a live resize can pause: the page
      // fits once its container has stood still (0.4 s for shell animations, 0.6 s for a pointer drag live resize or
      // sign-in window growth, 0.065 s for a system-animated window tile whose `viewDidEndLiveResize` lags ~350 ms).
      settleTimer?.invalidate()
      let delay: TimeInterval
      if divider {
        delay = Self.dividerFallbackSettleInterval
      } else {
        let longLiveResize = pointerLiveResize || main?.growthContentSize != nil
        delay = Self.settleDelay(inLiveResize: inLiveResize, usesLongLiveResizeSettle: longLiveResize)
      }
      let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.placePage(settled: true) }
      }
      RunLoop.main.add(timer, forMode: .common)   // live resize runs the event-tracking mode
      settleTimer = timer
    }
    var frame = CGRect(origin: CGPoint(x: pageInsets.left, y: liveTop ?? pageInsets.top), size: size)
    if keptNow {
      // Against the pane's right edge, which a right panel growing or giving back doesn't move: the page stays where it
      // is on screen, and the fill opens on its left. A page that moves is redrawn by its engine at each new position,
      // and its edge beside the fill showed a line while it did. The AppKit app moves the pane with Core Animation: its
      // autoresizing children move on the same curve (`LayerMotion`), so the page is held to the right there too.
      frame.origin.x = bounds.width - keptRightGap - size.width
    } else if heldSize != nil {
      frame.origin = wholePixelOrigin(frame.origin, overhang: CGSize(width: size.width - exact.width, height: size.height - exact.height))
    }
    page.autoresizingMask = keptNow ? [.minXMargin] : []
    if page.frame != frame {
      if page.frame.size != size { lastResize = ProcessInfo.processInfo.systemUptime }
      if ShellPerfCounters.enabled {
        ShellPerfCounters.pageFrameWrites += 1
        if page.window != nil { ShellPerfCounters.pageFrameWritesInWindow += 1 }
        if page.frame.size != size { ShellPerfCounters.pageResizes += 1 }
        ShellPerfCounters.touch()
      }
      page.frame = frame
    }
  }

  /// The page's corner on a whole device pixel of the window while the container moves (its frames land between
  /// pixels): the engine's picture was sampled between pixels, and where a page that can't draw yet (an `alert()`)
  /// still shows its old, narrower picture beside the background the engine fills the rest with, that picture's last
  /// column blended with what's behind the page: a darker line down the page all through the grow on a Retina screen in
  /// dark mode (a recording, 25 Nov). Moved up and left, never down or right, and only along a side where the
  /// held page overhangs its container (right, bottom), and never by more than it overhangs there (near a spring's end
  /// that can be under a pixel), so no strip opens. A move, not a resize: no layout.
  private func wholePixelOrigin(_ origin: CGPoint, overhang: CGSize) -> CGPoint {
    guard let window, window.backingScaleFactor > 0 else { return origin }
    let scale = window.backingScaleFactor
    let corner = convert(origin, to: nil)   // the window's coordinates are not flipped: the page's top is its max y
    let dx = overhang.width > 0 ? max((corner.x * scale).rounded(.down) / scale - corner.x, -overhang.width) : 0
    let dy = overhang.height > 0 ? min((corner.y * scale).rounded(.up) / scale - corner.y, overhang.height) : 0
    return CGPoint(x: origin.x + dx, y: origin.y + (isFlipped ? -dy : dy))
  }

  func hideAll() {
    let hadShown = hasShownView
    endDividerResize(place: false)
    for sub in subviews { sub.removeFromSuperview() }
    dropKeptSize()
    // No page to move: a page attached later starts from the probe, not from this one's motion.
    liveTop = nil
    attachedMidMotion = false
    if hadShown { attachmentChanged() }
  }

  /// The page's top inset as it moves (`topLink`, `slidePageTop`): entering or leaving focus mode the page's top moves
  /// with the band's edge, on the same frames, instead of jumping to its end at the first one. The page is moved, not
  /// resized, meanwhile (it keeps the larger of its sizes, as through the container's own animation) and fits once at
  /// the end.
  private var liveTop: CGFloat?
  /// The probe that drives `liveTop` (the main pane; other hosts' pages take their top at once).
  weak var topLink: PageTopLink?
  /// Until the settle pass clears the live top, not while it differs from the inset: a top laid out rounded, then
  /// exact, on each frame met the inset early on its rounded pass, which fitted the page ~170 ms before the end and the
  /// exact pass held it again. A direct change once the top has arrived ends it at once (`show`).
  private var topMoving: Bool { liveTop != nil }
  /// The page came while the top moved (`reach`).
  private var attachedMidMotion = false

  /// Exactly the probe's height, not rounded to pixels: rounded, it cost a third of focus mode's frames.
  func slidePageTop(to top: CGFloat) {
    // No page yet (made a turn later): nothing to move, and a live top left here would mark the page that comes as
    // attached mid-motion. It starts from the probe (`PageTopLink.top`) if the top still moves then.
    guard liveTop != top, !subviews.isEmpty else { return }
    liveTop = top
    placePage()
    // At the inset: the motion has arrived if it's still there a turn later (a rounded pass that meets the inset early
    // is moved off it before then). The page fits then, not at the settle pass 0.4 s on, which left it 40 pt taller
    // (and wider with a docked sidebar) than its card after every motion.
    guard top == pageInsets.top else { return }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let now = self.liveTop, now == top, now == self.pageInsets.top else { return }
        self.placePage(settled: true)
      }
    }
  }
}

/// `PaneContent`'s link from the page's top-inset probe to its container.
@MainActor final class PageTopLink {
  weak var container: BrowserContainerView?
  /// The probe's height now (the page's top as it moves): where a page attached mid-motion starts.
  var top: CGFloat?
  /// When the probe's height last changed (system uptime).
  var movedAt: TimeInterval = 0
  /// The top moves now: the probe changed within the last 0.1 s (a motion's frames come every 8-17 ms).
  var isMoving: Bool { ProcessInfo.processInfo.systemUptime - movedAt < 0.1 }
}

final class PageTopProbeView: NSView {
  var link: PageTopLink?
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    if let link, link.top != newSize.height { link.movedAt = ProcessInfo.processInfo.systemUptime }
    link?.top = newSize.height
    link?.container?.slidePageTop(to: newSize.height)
  }
}

final class PresentationCoverView: NSView {
  private var shown = false
  /// Still taking clicks: shown, or fading (a click mid-fade must not reach a page half out of sight).
  private var blocking = false
  private var fadeGeneration = 0
  /// Gone from sight: shown no more, its fade (if any) ended.
  var onHidden: (() -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    // The same wallpaper continues up behind the toolbar and fades with this cover.
    clipsToBounds = false
    wantsLayer = true
    layer?.opacity = 0
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Takes the clicks over the page only while it covers it, as itself (New Page's backdrop in it included).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard blocking, frame.contains(point), super.hitTest(point) != nil else { return nil }
    return self
  }

  func update(color: NSColor?, fade: Bool) {
    guard let layer else { return }
    if let color {
      effectiveAppearance.performAsCurrentDrawingAppearance { layer.backgroundColor = color.cgColor }
      guard !shown else { return }
      shown = true
      blocking = true
      fadeGeneration += 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeAllAnimations()
      isHidden = false
      layer.opacity = 1
      CATransaction.commit()
    } else {
      guard shown else { return }
      shown = false
      fadeGeneration += 1
      let generation = fadeGeneration
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      let from = layer.presentation()?.opacity ?? layer.opacity
      layer.opacity = 0
      if fade {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = 0
        animation.duration = Motion.duration(0.12)
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.setCompletionBlock { [weak self] in
          guard let self, self.fadeGeneration == generation else { return }
          self.blocking = false
          self.isHidden = true
          self.onHidden?()
        }
        layer.add(animation, forKey: "reveal")
      } else {
        layer.removeAllAnimations()
        blocking = false
        isHidden = true
        onHidden?()
      }
      CATransaction.commit()
    }
  }
}

/// Peek's spring in Core Animation (`PeekModalContainer.openSpring`), for what's animated on layers: the Peek's page
/// opening, the blur shrinking with the page.
enum PeekSpring {
  /// Peek's spring, on the curve of `spring(response:dampingFraction:)`.
  static let response: Double = 0.42
  static let dampingFraction: Double = 0.8

  /// SwiftUI's `spring(response:dampingFraction:)` as Core Animation's: stiffness (2π / response)², damping
  /// 4π · fraction / response, mass 1; at the app's length (`Motion`).
  static func animation(_ keyPath: String, from: Any?, to: Any) -> CASpringAnimation {
    let response = Motion.response(Self.response)
    let animation = CASpringAnimation(keyPath: keyPath)
    animation.mass = 1
    animation.stiffness = pow(2 * .pi / response, 2)
    animation.damping = 4 * .pi * dampingFraction / response
    animation.fromValue = from
    animation.toValue = to
    animation.duration = animation.settlingDuration  // motion: the spring is built at the app's response
    return animation
  }

  /// `layer` (a view's, `size` big) scaled to `scale` about its center: a view's layer turns about its anchor point (its
  /// corner for AppKit's), so move the center there, scale, move back.
  static func transform(scale: CGSize, of layer: CALayer, size: CGSize) -> CATransform3D {
    guard scale != CGSize(width: 1, height: 1) else { return CATransform3DIdentity }
    let pivot = CGPoint(x: (0.5 - layer.anchorPoint.x) * size.width, y: (0.5 - layer.anchorPoint.y) * size.height)
    var target = CATransform3DMakeTranslation(pivot.x, pivot.y, 0)
    target = CATransform3DScale(target, scale.width, scale.height, 1)
    return CATransform3DTranslate(target, -pivot.x, -pivot.y, 0)
  }
}
