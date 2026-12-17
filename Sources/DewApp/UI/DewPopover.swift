import Accelerate
import AppKit
import DewCore
import QuartzCore

// Dew's own popovers. The same calls as `NSPopover` (behavior,
// animation, delegate, content, show, close), so a caller only changes the type. From macOS 26 AppKit draws a popover's
// frame and arrow as Apple's Liquid Glass; Dew's popovers show in a panel of our own instead: our glass in a bubble
// with Apple's tip, the small glass's thin edge line, the page rows' emboss light on the body (none where the tip
// joins), and the page rows' shadow (EmbossedEdges: black 11.5 % / 45 %, 1.5 pt blur, 0.75 pt right and 1.25 pt down,
// outside the bubble only, 8 pt room) in a click-through window of its own (shadows go toward the bottom; no
// contact line or lift round raised glass). The mini-window's ⌄ list (MiniWindowWorkspaceList, shared) is
// one of them too.
//
// It floats over Dew's moving content, so its glass is live glass, never the clear "over the desktop" glass, cut by its
// host's mask (no glass works out its own way up). The popover's own color (`popoverFill`: `DewPopoverFill`, painted
// only by the frame view on this bubble's clip) lies on it, cut to the bubble, over the arrow too, as it did on
// Apple's. Every look is baked or static: the shadow and the light are pictures drawn when the bubble's shape changes,
// the glass is `MaxGlassView`, its fades are Core Animation on the windows' content layers, at the app's length.

/// A side of the anchor, or of the bubble.
enum PopoverEdge: Sendable, Equatable { case top, bottom, leading, trailing }

/// The bubble's measurements (a macOS 14 popover's tip).
enum PopoverBubbleMetrics {
  /// From the body's edge to the tip's point.
  static let tipLength: CGFloat = 7
  /// Half the tip's base, its soft feet included.
  static let tipHalfWidth: CGFloat = 9
  /// Along the edge, from where a corner tail leaves it to the corner (past the corner's curve).
  static let tailLength: CGFloat = 22
  /// Room around the bubble for its outline.
  static let outline: CGFloat = 1
  /// Closest the bubble comes to the screen's edge.
  static let screenMargin: CGFloat = 4
}

/// The tip's own shape (`PopoverTipStyle`, word for word): the folder peek's soft one, or Apple's popover tip.
enum PopoverTipStyle: Equatable, Sendable {
  case soft
  /// Apple's popover tip, measured on its create menu at 2x on macOS 27: straight sides at 46°, a round point and round
  /// feet into the edge.
  case apple

  enum Apple {
    static let length: CGFloat = 10.75
    static let sideAngle: CGFloat = 46 * .pi / 180
    static let pointRadius: CGFloat = 6
    static let footRadius: CGFloat = 7.5
    static var sideHalfWidth: CGFloat { (length + pointRadius * (1 / cos(sideAngle) - 1)) / tan(sideAngle) }
    static var halfWidth: CGFloat { sideHalfWidth + footRadius * tan(sideAngle / 2) }
  }

  var length: CGFloat { self == .apple ? Apple.length : PopoverBubbleMetrics.tipLength }
  var halfWidth: CGFloat { self == .apple ? Apple.halfWidth : PopoverBubbleMetrics.tipHalfWidth }
}

/// Where the tip sits on the bubble's edge facing what it points at (`PopoverBubbleTip`).
enum PopoverBubbleTip: Equatable, Sendable {
  /// At this distance from the edge's start (its left, or its top).
  case centered(CGFloat)
  /// The corner at the edge's end (right or bottom) or start becomes the point.
  case corner(atEnd: Bool)
}

/// The bubble's outline (`PopoverBubbleShape`): a continuous rounded rectangle with the tip merged into the edge facing
/// what it points at. Paths are top-down (y down), as the app's flipped views lay them out.
struct PopoverBubbleShape: Equatable {
  var side: PopoverEdge
  var tip: PopoverBubbleTip
  var cornerRadius: CGFloat
  var style: PopoverTipStyle = .soft

  /// The bubble in `rect`: its body with the tip (or tail) merged in, the tip reaching 2 pt into the body so the two
  /// merge without a seam.
  func path(in rect: CGRect) -> CGPath {
    let m = PopoverBubbleMetrics.self
    let along = side == .top || side == .bottom ? rect.width : rect.height
    // Drawn as if the tip were on top (`u` along the edge, `v` down from the point), then mapped onto `side`.
    func p(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
      switch side {
      case .top: CGPoint(x: rect.minX + u, y: rect.minY + v)
      case .bottom: CGPoint(x: rect.minX + u, y: rect.maxY - v)
      case .leading: CGPoint(x: rect.minX + v, y: rect.minY + u)
      case .trailing: CGPoint(x: rect.maxX - v, y: rect.minY + u)
      }
    }
    let t = style.length
    let body = Shapes.continuous(Self.body(of: self, in: rect), radius: cornerRadius)
    let extra = CGMutablePath()
    switch tip {
    case .centered(let c) where style == .apple:
      let a = PopoverTipStyle.Apple.self
      let hw = a.halfWidth, foot = a.sideHalfWidth
      let point = t + a.pointRadius * (1 / cos(a.sideAngle) - 1)
      extra.move(to: p(c - hw, t + 2))
      extra.addLine(to: p(c - hw, t))
      extra.addArc(tangent1End: p(c - foot, t), tangent2End: p(c, t - point), radius: a.footRadius)
      extra.addArc(tangent1End: p(c, t - point), tangent2End: p(c + foot, t), radius: a.pointRadius)
      extra.addArc(tangent1End: p(c + foot, t), tangent2End: p(c + hw, t), radius: a.footRadius)
      extra.addLine(to: p(c + hw, t))
      extra.addLine(to: p(c + hw, t + 2))
    case .centered(let c):
      let hw = m.tipHalfWidth
      extra.move(to: p(c - hw, t + 2))
      extra.addLine(to: p(c - hw, t))
      extra.addCurve(to: p(c, 0), control1: p(c - hw * 0.5, t), control2: p(c - hw * 0.35, 0))
      extra.addCurve(to: p(c + hw, t), control1: p(c + hw * 0.35, 0), control2: p(c + hw * 0.5, t))
      extra.addLine(to: p(c + hw, t + 2))
    case .corner(let atEnd):
      let u = { (x: CGFloat) in atEnd ? along - x : x }
      let tail = max(m.tailLength, cornerRadius * 2.2), square = cornerRadius * 2
      extra.move(to: p(u(tail), t))
      extra.addCurve(to: p(u(0), 0), control1: p(u(tail * 0.45), t), control2: p(u(1.5), t * 0.4))
      extra.addLine(to: p(u(0), t + square))
      extra.addLine(to: p(u(tail), t + square))
    }
    extra.closeSubpath()
    return body.union(extra)
  }

  /// The bubble's body in `rect`: the bubble without its tip (`PopoverTipArea.body`).
  static func body(of bubble: PopoverBubbleShape, in rect: CGRect) -> CGRect {
    let t = bubble.style.length
    return switch bubble.side {
    case .top: CGRect(x: rect.minX, y: rect.minY + t, width: rect.width, height: rect.height - t)
    case .bottom: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - t)
    case .leading: CGRect(x: rect.minX + t, y: rect.minY, width: rect.width - t, height: rect.height)
    case .trailing: CGRect(x: rect.minX, y: rect.minY, width: rect.width - t, height: rect.height)
    }
  }

  /// The part of the bubble that isn't its body: the tip, or the squared-off corner tail (`PopoverTipArea`).
  func tipArea(in rect: CGRect) -> CGPath {
    path(in: rect).subtracting(Shapes.continuous(Self.body(of: self, in: rect), radius: cornerRadius))
  }
}

/// Where a `DewPopover` goes for a body of a given size, beside its anchor (all in screen points, y up).
struct DewPopoverLayout: Equatable, Sendable {
  /// The bubble's tip: Apple's popover tip.
  static let tipStyle = PopoverTipStyle.apple

  /// The bubble, its tip included.
  var frame: CGRect
  /// Where the bubble sits next to the anchor: the asked side, or the other one when only that one has room; with room
  /// on neither, the roomier one, moved onto the screen (it may then cover part of its anchor).
  var placement: PopoverEdge
  /// The bubble's edge carrying the tip (the one facing the anchor).
  var side: PopoverEdge
  var tip: PopoverBubbleTip

  /// Next to `anchor` on `preferred` (its tip at the anchor's middle), slid along to stay on `screen`. Beside it
  /// (leading or trailing), `lowest` is the lowest its bottom may sit (a popover from a row at the bottom of another
  /// popover, level with that one's bottom): it slides up, its tip still at the anchor's middle and on its edge's flat
  /// part.
  static func place(body: CGSize, anchor a: CGRect, screen s: CGRect, preferred: PopoverEdge, cornerRadius: CGFloat,
                    lowest: CGFloat? = nil) -> Self {
    let style = tipStyle
    let t = style.length, margin = PopoverBubbleMetrics.screenMargin
    func opposite(_ e: PopoverEdge) -> PopoverEdge {
      switch e {
      case .top: .bottom
      case .bottom: .top
      case .leading: .trailing
      case .trailing: .leading
      }
    }
    func fits(_ e: PopoverEdge) -> Bool {
      switch e {
      case .bottom: a.minY - t - body.height >= s.minY + margin
      case .top: a.maxY + t + body.height <= s.maxY - margin
      case .leading: a.minX - t - body.width >= s.minX + margin
      case .trailing: a.maxX + t + body.width <= s.maxX - margin
      }
    }
    func room(_ e: PopoverEdge) -> CGFloat {
      switch e {
      case .bottom: a.minY - s.minY
      case .top: s.maxY - a.maxY
      case .leading: a.minX - s.minX
      case .trailing: s.maxX - a.maxX
      }
    }
    func clamp(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { max(lo, min(v, hi)) }
    let flipped = opposite(preferred)
    let placement = fits(preferred) ? preferred : fits(flipped) ? flipped : room(flipped) > room(preferred) ? flipped : preferred
    // A soft tip needs the edge's flat part on both sides of its point (a continuous corner is flat from 0.8 radii in);
    // off it, the nearer corner is the tip.
    let flat = cornerRadius * 0.8 + style.halfWidth
    let frame: CGRect, side: PopoverEdge, offset: CGFloat, along: CGFloat
    switch placement {
    case .bottom, .top:
      let x = clamp(a.midX - body.width / 2, s.minX + margin, s.maxX - margin - body.width)
      let natural = placement == .bottom ? a.minY - t - body.height : a.maxY
      let y = fits(placement) ? natural : clamp(natural, s.minY + margin, s.maxY - margin - body.height - t)
      frame = CGRect(x: x, y: y, width: body.width, height: body.height + t)
      side = placement == .bottom ? .top : .bottom
      offset = a.midX - x
      along = body.width
    case .leading, .trailing:
      // Raised to `lowest`, never so far that its tip leaves the flat part.
      let floor = lowest.map { min($0, a.midY - flat - 0.5) } ?? -.infinity
      let y = clamp(a.midY - body.height / 2, max(s.minY + margin, floor), s.maxY - margin - body.height)
      let natural = placement == .trailing ? a.maxX : a.minX - t - body.width
      let x = fits(placement) ? natural : clamp(natural, s.minX + margin, s.maxX - margin - body.width - t)
      frame = CGRect(x: x, y: y, width: body.width + t, height: body.height)
      side = placement == .trailing ? .leading : .trailing
      offset = y + body.height - a.midY
      along = body.height
    }
    let tip: PopoverBubbleTip = offset >= flat && offset <= along - flat ? .centered(offset) : .corner(atEnd: offset > along / 2)
    return .init(frame: frame, placement: placement, side: side, tip: tip)
  }
}

/// Dew's own popover (`DewPopover`): what `NSPopover` does for Dew, in our glass. Its delegate hears `popoverWillShow`,
/// `popoverDidShow`, `popoverWillClose` and `popoverDidClose` as `NSPopover`'s would, with this popover as the
/// notification's object.
///
/// Like AppKit's: `.transient` closes on a click anywhere outside it (in Dew or another app), on Esc and when Dew goes to
/// the background; `.semitransient` on a click elsewhere in Dew and on Esc; `.applicationDefined` only when told. The
/// click that closes it still goes on to what's under it, except a click on what it points at (its button): that one
/// only closes it, so a second click on the button closes it and a third opens it again (`anchorClickOnlyCloses`). Its
/// window takes the keyboard when it shows, as `PanelKeyboard` allows (with Dew behind another app it would take the
/// Mac's), VoiceOver reads it as a popover, and it goes with the window it was shown from.
@MainActor
final class DewPopover: NSObject {
  /// The bubble's corners: the folder peek's (concentric with the sidebar's pills, 6 pt in).
  static let cornerRadius: CGFloat = Metrics.tabRowCornerRadius + 6
  /// Around the bubble in its shadow's window: as far as the page rows' shadow reaches (`EmbossedEdges.shadowMaskReach`).
  static let margin: CGFloat = Emboss.reach

  var behavior: NSPopover.Behavior = .applicationDefined { didSet { if isShown, !closing { watch() } } }
  var animates = true
  /// A left click on what it points at only closes it. Off for an anchor that is more than its button (a workspace's
  /// whole title, a row, the top bar, a page's text): that click closes it and goes on.
  var anchorClickOnlyCloses = true
  weak var delegate: NSPopoverDelegate?
  var contentViewController: NSViewController? {
    didSet {
      guard oldValue !== contentViewController else { return }
      sizeObservation = nil
      if isShown, !closing { install() }
    }
  }
  /// Its content's size; zero takes the content's own (its preferred size, else what fits it).
  var contentSize: NSSize = .zero { didSet { if isShown, contentSize != oldValue { place() } } }
  /// Beside its anchor, how far below the anchor's bottom its own bottom may sit at most (nil: centered on the anchor).
  var lowestBelowAnchor: CGFloat? { didSet { if isShown, oldValue != lowestBelowAnchor { place() } } }
  /// Its window's look; nil takes the look of the view it points at.
  var appearance: NSAppearance? {
    didSet {
      guard let panel, isShown else { return }
      panel.appearance = appearance ?? positioningView?.effectiveAppearance
      shadow?.appearance = panel.appearance
      place()
    }
  }
  /// `followTheme`'s watch on the theme, while the popover lives.
  private var themeWatch: StateObservation?

  /// A popover open while the theme changes (light and dark, Magic's colors from the page's picture) takes the new
  /// look at once. A site sets the look as it shows; this keeps it the theme's from now on (`appearance`, Increase
  /// Contrast's variant where `highContrast` and the Mac asks for it), and runs `changed` after each change of the
  /// theme, for the site's own fill.
  func followTheme(_ app: AppState, highContrast: Bool = false, changed: (@MainActor () -> Void)? = nil) {
    appearance = Self.themeAppearance(dark: PaletteColors(app.palette).resolvedColorScheme == .dark, highContrast: highContrast)
    themeWatch = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
      guard let self else { return }
      let now = Self.themeAppearance(dark: colors.resolvedColorScheme == .dark, highContrast: highContrast)
      if self.appearance?.name != now?.name { self.appearance = now }
      changed?()
    }
  }

  private static func themeAppearance(dark: Bool, highContrast: Bool) -> NSAppearance? {
    let contrast = highContrast && NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    return NSAppearance(named: contrast ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua) : (dark ? .darkAqua : .aqua))
  }

  /// From `show` until it has closed (through its closing fade).
  private(set) var isShown = false
  /// Closing: through its closing fade (still `isShown`).
  var isClosing: Bool { closing }
  /// Its window while it shows.
  var window: NSWindow? { isShown ? panel : nil }
  /// What it points at, in the view it was shown from (`NSPopover`'s).
  var positioningRect = NSRect.zero { didSet { if positioningRect != oldValue { reposition() } } }

  private var panel: DewPopoverWindow?
  /// The bubble's shadow, in a window of its own under the panel that takes no clicks: a click next to the bubble goes
  /// to what's under it, as with AppKit's popover, whose shadow is the window server's.
  private var shadow: DewBubbleShadowWindow?
  private var frameView: DewPopoverFrameView?
  private weak var positioningView: NSView?
  private var preferredSide = PopoverEdge.bottom
  private var closing = false
  /// Bumped by each close, so an older close's fade ending doesn't end a later showing.
  private var closeCount = 0
  private var monitors: [Any] = []
  private var observers: [NSObjectProtocol] = []
  private var parentObserver: NSObjectProtocol?
  private var sizeObservation: NSKeyValueObservation?
  /// Itself, from `show` until it has closed, as AppKit holds a shown `NSPopover`: an owner letting it go (a title the
  /// sidebar dropped) doesn't leave its windows up with nothing left to close them.
  private var heldWhileShown: DewPopover?
  /// In the view it points at: that view leaving its window closes it, as AppKit's `NSPopover` closes then.
  private var anchorWatch: DewPopoverAnchorWatch?

  override init() { super.init() }

  /// Its last close came from what it points at leaving the window (a row the list replaced), not from the person: its
  /// delegate can leave what asked for it to a replacement shown in the same turn. Cleared as it shows again.
  private(set) var closedForAnchorLoss = false

  /// Whether it took the keyboard as it showed (`PanelKeyboard`): false while it shows without it.
  private(set) var tookKeyboard = false

  /// `NSPopover`'s: `edge` is an edge of `rect` in `view`'s own coordinates (`minY` is the top in a flipped view).
  /// `personAsked`: the person asked for it from another app (`PanelKeyboard`, rule 4: the menu-bar icon's).
  func show(relativeTo rect: NSRect, of view: NSView, preferredEdge edge: NSRectEdge, personAsked: Bool = false) {
    let side: PopoverEdge = switch edge {
    case .minX: .leading
    case .maxX: .trailing
    case .minY: view.isFlipped ? .top : .bottom
    case .maxY: view.isFlipped ? .bottom : .top
    @unknown default: .bottom
    }
    show(relativeTo: rect, of: view, side: side, personAsked: personAsked)
  }

  /// Shows it on `side` of `rect` (in `view`), as on screen: `.bottom` hangs it below, `.trailing` puts it to the right.
  /// It takes the keyboard only as `PanelKeyboard` says: shown by an agent while Dew is behind, it doesn't show at all
  /// (its delegate hears it close, so a binding goes back), and the agent's command fails.
  func show(relativeTo rect: NSRect, of view: NSView, side: PopoverEdge, personAsked: Bool = false) {
    guard let parent = view.window, contentViewController != nil else { return }
    if closing { finishClose() }
    if isShown {
      positioningView = view
      positioningRect = rect
      preferredSide = side
      watchAnchor(view)
      place()
      return
    }
    let keyboard = PanelKeyboard.decide(opener: parent, personAsked: personAsked)
    if keyboard == .refuse {
      PanelKeyboard.refuse("a popover")
      refused()
      return
    }
    positioningView = view
    positioningRect = rect
    preferredSide = side
    watchAnchor(view)
    closedForAnchorLoss = false
    isShown = true
    tookKeyboard = keyboard == .take
    heldWhileShown = self
    delegate?.popoverWillShow?(note(NSPopover.willShowNotification))
    let panel = self.panel ?? makePanel()
    let shadow = self.shadow ?? DewBubbleShadowWindow()
    self.shadow = shadow
    panel.appearance = appearance ?? view.effectiveAppearance
    shadow.appearance = panel.appearance
    install()
    place()
    let fades = animates && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    for window in [shadow, panel] as [NSWindow] {
      Self.setOpacity(window, fades ? 0 : 1)
      window.level = parent.level
      parent.addChildPanel(window, ordered: .above)
    }
    panel.order(.above, relativeTo: shadow.windowNumber)
    panel.fading = false
    // Key: PanelKeyboard decided. Without the keyboard it's already ordered in, as its parent's child.
    if keyboard == .take { panel.makeKeyAndOrderFront(nil) }
    // A window's first order-in makes the content's first key view its first responder (a picker's search field),
    // with the keyboard or without; one shown before (a spare, or this popover's own again) gets that only here, so every
    // open is as a first one.
    if panel.shownBefore, panel.firstResponder === panel, let frameView {
      panel.recalculateKeyViewLoop()
      if let first = frameView.nextValidKeyView, first !== frameView, first.isDescendant(of: frameView) { panel.makeFirstResponder(first) }
    }
    panel.shownBefore = true
    watch()
    parentObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: parent,
                                                            queue: nil) { [weak self] _ in
      MainActor.assumeIsolated { self?.closeNow() }
    }
    NSAccessibility.post(element: panel, notification: .created)
    guard fades else {
      delegate?.popoverDidShow?(note(NSPopover.didShowNotification))
      return
    }
    let count = closeCount
    Self.fade([panel, shadow], to: 1, duration: Motion.duration(0.12)) { [weak self] in
      guard let self, self.isShown, !self.closing, self.closeCount == count else { return }
      self.delegate?.popoverDidShow?(self.note(NSPopover.didShowNotification))
    }
  }

  /// Not shown (`PanelKeyboard`'s refusal): its delegate hears it close on the next turn, outside the update that may
  /// have shown it, unless it was shown since. Held until then: an owner that keeps a popover only once it's shown (the
  /// translator's) has let it go by then, and its binding would stay "open".
  private func refused() {
    let count = closeCount
    DispatchQueue.main.async { [self] in
      MainActor.assumeIsolated {
        guard !self.isShown, self.closeCount == count else { return }
        self.delegate?.popoverWillClose?(self.note(NSPopover.willCloseNotification))
        self.delegate?.popoverDidClose?(self.note(NSPopover.didCloseNotification))
      }
    }
  }

  /// `NSPopover`'s `performClose`: no delegate here can refuse, so the same as `close`.
  func performClose(_ sender: Any?) { close() }

  /// Closes it (faded unless `animates` is off). Closing already: ends now if `animates` was turned off.
  func close() {
    guard isShown else { return }
    if closing {
      if !animates { finishClose() }
      return
    }
    closing = true
    closeCount &+= 1
    unwatch()
    delegate?.popoverWillClose?(note(NSPopover.willCloseNotification))
    guard closing else { return }   // the delegate showed it again
    // Gone for the person from here, through its fade: no new click on it, the keyboard to its window (past a popover
    // fading out too). Not `ignoresMouseEvents`: set at all, it stops clicks on its clear parts going through for good.
    if let panel {
      panel.fading = true
      var parent = panel.parent
      while let fadingToo = parent as? DewPopoverWindow, fadingToo.fading { parent = fadingToo.parent }
      // Key: it had the keyboard, so its parent keeps it in Dew.
      if panel.isKeyWindow, let parent, parent.isVisible { parent.makeKey() }
    }
    guard let panel, animates, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
      finishClose()
      return
    }
    let count = closeCount
    // Holds itself until it's out, even if its owner lets it go now.
    // From now, not from the event: a close can come outside any event (Esc sent straight, a binding set later), and a
    // press 0.4 s back would have ended its fade before it began (it went at once, and took the click).
    Self.fade([panel, shadow].compactMap { $0 }, to: 0, duration: Motion.duration(0.1), fromEvent: false) {
      guard self.closing, self.closeCount == count else { return }
      self.finishClose()
    }
  }

  /// Closes it at once, with no fade.
  func closeNow() {
    let animated = animates
    animates = false
    close()
    animates = animated
  }

  /// Places it again (the view it points at moved, or its content's size changed).
  func reposition() { if isShown, !closing { place() } }

  private func finishClose() {
    guard closing else { return }
    closing = false
    isShown = false
    tookKeyboard = false
    if let parentObserver { NotificationCenter.default.removeObserver(parentObserver) }
    parentObserver = nil
    if let panel {
      let parent = panel.parent
      // Key: it had the keyboard, so its parent keeps it in Dew.
      if panel.isKeyWindow, let parent, parent.isVisible { parent.makeKey() }
      for window in [panel, shadow].compactMap({ $0 }) as [NSWindow] {
        window.contentView?.layer?.removeAnimation(forKey: "dew.popover.fade")
        parent?.removeChildPanel(window)
        window.orderOut(nil)
      }
      // Its content leaves the window, as it leaves AppKit's popover's, and its pictures and look go with it: nothing
      // kept for a shape it no longer shows, nothing rebaked for one on a change of light or dark while it's out.
      frameView?.setContent(nil)
      frameView?.forget()
      shadow?.forget()
      // The windows, out and empty, for the next popover to show: this one takes a pair again if it shows again. Not
      // with a window of its own still on it (a popover from inside it, fading out), which would show with the next.
      if let frameView, let shadow, Self.spares.count < Self.sparesKept, (panel.childWindows ?? []).isEmpty {
        panel.owner = nil
        panel.onCancel = nil
        // Marks its content put on the window go with the content (`DewMenuList`'s hidden from agents).
        panel.identifier = nil
        Self.spares.append(Spare(panel: panel, frameView: frameView, shadow: shadow))
        self.panel = nil
        self.frameView = nil
        self.shadow = nil
      }
    }
    sizeObservation = nil
    if let watch = anchorWatch {
      // Out on the next turn: this close can come from inside AppKit telling the anchor's views they left the window.
      watch.popover = nil
      DispatchQueue.main.async {
        MainActor.assumeIsolated { if watch.popover == nil { watch.removeFromSuperview() } }
      }
    }
    anchorWatch = nil
    delegate?.popoverDidClose?(note(NSPopover.didCloseNotification))
    // Last: the owner may have let it go, and this was the one hold left.
    heldWhileShown = nil
  }

  /// Puts the watch in `view` (the view it points at), out of the one it was in.
  private func watchAnchor(_ view: NSView) {
    let watch = anchorWatch ?? DewPopoverAnchorWatch()
    anchorWatch = watch
    watch.popover = self
    guard watch.superview !== view else { return }
    watch.popover = nil
    watch.removeFromSuperview()
    watch.popover = self
    view.addSubview(watch)
  }

  /// The watch left its window: the view it points at left the window (closed, as `NSPopover`'s), or that view's own
  /// code took the watch out while the view stays (back in a turn later).
  fileprivate func anchorWatchLeftWindow(_ watch: DewPopoverAnchorWatch) {
    guard watch === anchorWatch, isShown, !closing else { return }
    guard watch.superview == nil else {
      closedForAnchorLoss = true
      close()
      return
    }
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.anchorWatch === watch, self.isShown, !self.closing, watch.superview == nil else { return }
        guard let view = self.positioningView, view.window != nil else {
          self.closedForAnchorLoss = true
          self.close()
          return
        }
        view.addSubview(watch)
      }
    }
  }

  private func note(_ name: Notification.Name) -> Notification { Notification(name: name, object: self) }

  /// A window's content layer opacity (the window itself stays opaque to the window server's ordering; its fade is Core
  /// Animation on its content).
  private static func setOpacity(_ window: NSWindow, _ opacity: Float) {
    guard let layer = window.contentView?.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.removeAnimation(forKey: "dew.popover.fade")
    layer.opacity = opacity
    CATransaction.commit()
  }

  /// Fades the windows' content to `opacity` over `duration`, then `done`. `fromEvent`: counted from the event being
  /// handled (below), else from now.
  private static func fade(_ windows: [NSWindow], to opacity: Float, duration: CFTimeInterval, fromEvent: Bool = true,
                           done: @escaping @MainActor () -> Void) {
    // The event being handled, when it's this one (a click, a key: its time is on the same clock as Core Animation's);
    // else now.
    let now = CACurrentMediaTime()
    let event = fromEvent ? NSApp.currentEvent : nil
    let start = event.map { now - $0.timestamp < 0.5 && $0.timestamp <= now ? $0.timestamp : now } ?? now
    CATransaction.begin()
    CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
    for window in windows {
      guard let layer = window.contentView?.layer else { continue }
      let from = layer.presentation()?.opacity ?? layer.opacity
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.opacity = opacity
      CATransaction.commit()
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = from
      fade.toValue = opacity
      fade.duration = duration  // motion: the callers pass Motion.duration
      // Eased in and out, and counted on the wall clock from the press or key that asked for it, not from Core
      // Animation's commit: a popover whose content takes 100 ms to lay out is that far into its fade when it first
      // draws (the "…" list: no fade seen). Played whole after the layout, linear, it came in late.
      fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      fade.beginTime = layer.convertTime(start, from: nil)  // motion: the wall-clock start of the caller's Motion.duration fade
      fade.fillMode = .backwards
      layer.add(fade, forKey: "dew.popover.fade")
    }
    CATransaction.commit()
  }

  // MARK: The window

  /// Windows a closed popover gave back, ordered out and empty, for the next one that shows: making a new pair and ordering
  /// it in for the first time cost every open 9–21 ms of the click in a Release build, when each popover made its own.
  /// Two pairs at most: the popovers that show at once are one and the one closing as it opens.
  private struct Spare {
    let panel: DewPopoverWindow
    let frameView: DewPopoverFrameView
    let shadow: DewBubbleShadowWindow
  }
  private static var spares: [Spare] = []
  private static let sparesKept = 2

  private func makePanel() -> DewPopoverWindow {
    if shadow == nil, let spare = Self.spares.popLast() {
      shadow = spare.shadow
      return adopt(spare.panel, frameView: spare.frameView)
    }
    return adopt(DewPopoverWindow(), frameView: DewPopoverFrameView(frame: .zero))
  }

  /// `panel` this popover's, with `frameView` its content: a new pair, or a spare one.
  private func adopt(_ panel: DewPopoverWindow, frameView: DewPopoverFrameView) -> DewPopoverWindow {
    panel.owner = self
    panel.fading = false
    if panel.contentView !== frameView { panel.contentView = frameView }
    panel.onCancel = { [weak self] in
      guard let self, self.behavior != .applicationDefined else { return }
      self.close()
    }
    self.panel = panel
    self.frameView = frameView
    return panel
  }

  private func install() {
    guard let frameView, let controller = contentViewController else { return }
    frameView.setContent(controller.view)
    sizeObservation = controller.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
      MainActor.assumeIsolated { self?.reposition() }
    }
  }

  /// The content's size: `contentSize` when set, else its controller's preferred size, else what fits it.
  private func bodySize() -> NSSize {
    if contentSize.width > 0, contentSize.height > 0 { return contentSize }
    guard let controller = contentViewController else { return .zero }
    let preferred = controller.preferredContentSize
    if preferred.width > 0, preferred.height > 0 { return preferred }
    let fitting = controller.view.fittingSize
    if fitting.width > 0, fitting.height > 0 { return fitting }
    return controller.view.frame.size
  }

  private func place() {
    guard let panel, let frameView, let view = positioningView, let parent = view.window else { return }
    let anchor = parent.convertToScreen(view.convert(positioningRect, to: nil))
    let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? anchor.insetBy(dx: -2000, dy: -2000)
    let body = bodySize()
    let layout = DewPopoverLayout.place(body: body, anchor: anchor, screen: screen, preferred: preferredSide,
                                        cornerRadius: Self.cornerRadius, lowest: lowestBelowAnchor.map { anchor.minY - $0 })
    let shape = PopoverBubbleShape(side: layout.side, tip: layout.tip, cornerRadius: Self.cornerRadius, style: DewPopoverLayout.tipStyle)
    let dark = ColorMath.isDark(panel.appearance ?? view.effectiveAppearance)
    frameView.apply(layout, shape: shape, body: body, dark: dark, scale: parent.backingScaleFactor)
    if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
    // The window's view at the window's size, whatever AppKit did with the frame.
    let windowSize = panel.contentRect(forFrameRect: panel.frame).size
    if frameView.frame != CGRect(origin: .zero, size: windowSize) { frameView.frame = CGRect(origin: .zero, size: windowSize) }
    shadow?.show(shape, bubble: layout.frame, margin: Self.margin, dark: dark,
                 scale: parent.backingScaleFactor)
  }

  // MARK: What closes it

  private func watch() {
    unwatch()
    guard behavior != .applicationDefined else { return }
    let downs: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    // Pointer action: none — a click outside a popover closes it
    if let local = NSEvent.addLocalMonitorForEvents(matching: downs, handler: { [weak self] event in
      let onAnchor = MainActor.assumeIsolated { self?.mouseDown(event) ?? false }
      return onAnchor ? nil : event
    }) { monitors.append(local) }
    guard behavior == .transient else { return }
    // Pointer action: none — a click in another app closes a transient popover
    if let global = NSEvent.addGlobalMonitorForEvents(matching: downs, handler: { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.underModalOpenedFromIt else { return }
        self.close()
      }
    }) { monitors.append(global) }
    observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                            queue: nil) { [weak self] _ in
      MainActor.assumeIsolated {
        // Its own dialog (`runModal`) may be another process's window: Dew going behind it isn't leaving.
        guard let self, !self.underModalOpenedFromIt else { return }
        self.close()
      }
    })
  }

  private func unwatch() {
    for monitor in monitors { NSEvent.removeMonitor(monitor) }
    monitors = []
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers = []
  }

  /// A press in Dew: outside the bubble (its shadow's room counts as outside) and outside any window it put up itself
  /// (a popover from inside it, a child of its window) closes it. True: the press was a left click on what it points at,
  /// which only closes it (dropped, with its drags and release), so the button's action doesn't open it again. Opening
  /// still (its fade), it closes the same.
  @discardableResult
  func mouseDown(_ event: NSEvent) -> Bool {
    guard isShown, !closing, let panel, !underModalOpenedFromIt else { return false }
    var window = event.window
    while let w = window, w !== panel { window = w.parent }
    if window == nil {
      let onAnchor = anchorClickOnlyCloses && isOnAnchor(event)
      close()
      if onAnchor { Self.dropRelease() }
      return onAnchor
    }
    if event.window === panel, frameView?.bubbleContains(event.locationInWindow) == false { close() }
    return false
  }

  /// How many app-modal dialogs it runs now (`runModal`).
  private var ownModals = 0

  /// A dialog it opens itself, run app-modal (`body` runs it: the workspace editor's Custom tab's file chooser,
  /// `IconCustomDrop`): presses in it aren't clicks outside. They closed the editor behind the chooser (and canceled a
  /// new workspace being set up), and a picked image had nothing left to go to. The chooser's panel may be drawn by
  /// another process (its clicks then reach the global monitor), so neither monitor closes it meanwhile. Only its own
  /// dialogs: another window's dialog leaves its rules as they are.
  func runModal<T>(_ body: () -> T) -> T {
    ownModals += 1
    defer { ownModals -= 1 }
    return body()
  }

  /// The popover whose window `view` is in (nil: not in one).
  static func owning(_ view: NSView) -> DewPopover? { (view.window as? DewPopoverWindow)?.owner }

  private var underModalOpenedFromIt: Bool { ownModals > 0 }

  /// A left press (not a control-click, the context menu's) on the visible part of `positioningRect`, in its view's window.
  private func isOnAnchor(_ event: NSEvent) -> Bool {
    guard event.type == .leftMouseDown, !event.modifierFlags.contains(.control), let view = positioningView,
          let window = view.window, event.window === window
    else { return false }
    let rect = positioningRect.intersection(view.visibleRect)
    return !rect.isEmpty && view.convert(rect, to: nil).contains(event.locationInWindow)
  }

  /// The dropped press's drags and release go nowhere either (a release alone could still reach the button). Ends at that
  /// release, or at the next press should the release never come here.
  private static func dropRelease() {
    @MainActor final class Monitor { var token: Any? }
    let monitor = Monitor()
    let type = (drag: NSEvent.EventType.leftMouseDragged, up: NSEvent.EventType.leftMouseUp)
    // Pointer action: none — the closing click's drags and release go nowhere
    monitor.token = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
      let kind = event.type
      if kind == type.drag { return nil }
      MainActor.assumeIsolated {
        if let token = monitor.token { NSEvent.removeMonitor(token) }
        monitor.token = nil
      }
      return kind == type.up ? nil : event
    }
  }
}

/// A hidden, empty view in the one a `DewPopover` points at (`DewPopover.anchorWatch`): it hears that view leave its
/// window, which closes the popover. No clicks, nothing in VoiceOver's tree, no size.
final class DewPopoverAnchorWatch: NSView {
  weak var popover: DewPopover?

  init() {
    super.init(frame: .zero)
    isHidden = true
    autoresizingMask = []
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { popover?.anchorWatchLeftWindow(self) }
  }
}

/// A `DewPopover`'s window (`DewPopoverWindow`, word for word): borderless and see-through (the bubble draws its own
/// glass, its shadow is a window of its own); it takes the keyboard without making Dew's window give up being the main
/// one, and Esc asks it to close.
final class DewPopoverWindow: NSPanel {
  var onCancel: (() -> Void)?
  /// The popover it's the window of (`DewPopover.owning`).
  weak var owner: DewPopover?
  /// It has been on screen: AppKit gave its first key view the keyboard then, and won't again (`DewPopover.show`).
  var shownBefore = false

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
    setAccessibilityRole(.popover)
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  /// Where it's placed, exactly: macOS keeps a window below the menu bar, and a bubble near the screen's top moved off
  /// its tip.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

  override func cancelOperation(_ sender: Any?) { onCancel?() }

  /// Closing (its fade, `DewPopover.close`): it takes no new click.
  var fading = false { didSet { if !fading { pressing = false } } }
  /// A press on it is under way (its release still to come).
  private var pressing = false

  // Pointer action: none — closing (its fade), it takes no new click; a press begun before still gets its release
  override func sendEvent(_ event: NSEvent) {
    switch event.type {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      if fading { return }
      pressing = true
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      if fading, !pressing { return }
      pressing = false
    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      if fading, !pressing { return }
    case .scrollWheel, .mouseMoved:
      if fading { return }
    default: break
    }
    super.sendEvent(event)
  }

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
      onCancel?()
    } else {
      super.keyDown(with: event)
    }
  }
}

/// The window's view (`DewPopoverFrameView` + `DewPopoverChrome`'s glass and rim, in AppKit): our glass under the
/// bubble, Increase Contrast's veil over it, the content cut to the bubble, then the thin edge line, the page rows' emboss
/// light on the body (none where the tip joins) and Increase Contrast's edge over the content (`maxGlassContrastEdgeOver`:
/// the glass would leave it under the content's fill, where it all but vanished).
final class DewPopoverFrameView: NSView {
  /// The glass's host: flipped and layer-backed, so its mask takes the bubble's top-down path as it is, as the Tips
  /// card's and the folder peek's do. The glass itself is a plain rectangle inside it. A glass cut by its
  /// own free-path mask worked out which way was up from its layer chain, once, before the window had taken that chain
  /// in, and kept it: the + menu's glass showed upside down under its right-way-up rim (two outlines, 0.0.156).
  private let glassHost = DewPopoverLayerView()
  private let glassMask = CAShapeLayer()
  private let glass = MaxGlassView()
  /// Increase Contrast's veil (`MaxGlassContrastLook.veil`): over the backdrop, under the content's fill.
  private let veilView = DewPopoverLayerView()
  private let veil = CAShapeLayer()
  /// The bubble's rect: the content in it, cut to the bubble's shape.
  private let clip = DewPopoverClipView()
  private let mask = CAShapeLayer()
  private let rim = MaxGlassRimView()
  /// The emboss light and Increase Contrast's edge, over the content.
  private let overlay = DewPopoverLayerView()
  private let light = CALayer()
  private let edge = CAShapeLayer()
  private let edgeClip = CAShapeLayer()
  private var content: NSView?
  private var placed: DewPopoverLayout?
  private var body = CGSize.zero
  private var shape: PopoverBubbleShape?
  private var dark = false
  /// The bubble's outline in this view's (flipped) bounds.
  private var bubblePath: CGPath?
  /// The scale its light is baked at (`apply`).
  private var scale: CGFloat?
  /// `MaxGlassDisplay`'s two flags, read in `displayFlags` (layout reads only these).
  private var increaseContrast = false
  private var reduceTransparency = false
  private var displayFlags: StateObservation?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    let still: [String: CAAction] = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
                                     "bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "hidden": NSNull(),
                                     "contentsScale": NSNull()]
    for layer in [glassMask, veil, mask, light, edge, edgeClip] as [CALayer] { layer.actions = still }
    glass.outline = .rect(radius: 0, continuous: false)
    glassHost.layer?.mask = glassMask
    glassHost.addSubview(glass)
    veil.fillColor = nil
    veilView.layer?.addSublayer(veil)
    clip.wantsLayer = true
    clip.layer?.mask = mask
    edge.fillColor = nil
    edge.mask = edgeClip
    overlay.layer?.addSublayer(light)
    overlay.layer?.addSublayer(edge)
    for view in [glassHost, veilView, clip, rim, overlay] as [NSView] { addSubview(view) }
    let flags = MaxGlassDisplay.shared
    increaseContrast = flags.increaseContrast
    reduceTransparency = flags.reduceTransparency
    displayFlags = StateObservation(value: { [flags.increaseContrast, flags.reduceTransparency] }, changed: { [weak self] _ in
      guard let self else { return }
      self.increaseContrast = flags.increaseContrast
      self.reduceTransparency = flags.reduceTransparency
      self.applyContrast()
    })
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func setContent(_ view: NSView?) {
    guard view !== content else { return }
    content?.removeFromSuperview()
    content = view
    guard let view else { return }
    view.autoresizingMask = []
    clip.addSubview(view)
    // In the popover now: its color (`DewPopoverFill.paint`, from its layout) reaches this frame view only from here.
    view.needsLayout = true
    needsLayout = true
  }

  /// `scale`: the screen it's going to show on (its parent's): a window last on another screen still has that one's.
  func apply(_ layout: DewPopoverLayout, shape: PopoverBubbleShape, body: CGSize, dark: Bool, scale: CGFloat) {
    guard layout != placed || body != self.body || shape != self.shape || dark != self.dark || scale != self.scale else { return }
    let reshaped = layout.frame.size != placed?.frame.size || shape != self.shape || dark != self.dark || scale != self.scale
    self.scale = scale
    placed = layout
    self.body = body
    self.shape = shape
    self.dark = dark
    let size = layout.frame.size
    let path = shape.path(in: CGRect(origin: .zero, size: size))
    bubblePath = path
    if reshaped {
      glass.dark = dark
      rim.shape = { [shape] rect in shape.path(in: rect) }
      bakeLight(shape: shape, size: drawnSize(size))
    }
    applyContrast()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    // Baked at its window's scale already (`apply`): not again.
    guard let window, window.backingScaleFactor != scale else { return }
    scale = window.backingScaleFactor
    if let shape, let placed { bakeLight(shape: shape, size: drawnSize(placed.frame.size)) }
  }

  /// Out of use (its popover closed): its light's picture let go, and the shape, look and color it showed forgotten,
  /// so the next content it shows starts as in a new frame view.
  func forget() {
    light.contents = nil
    light.sublayers = nil
    placed = nil
    shape = nil
    bubblePath = nil
    scale = nil
    paint(nil)
  }

  /// The size the bubble's glass and rim are drawn at: on whole pixels (a half going up). The bubble is the body plus
  /// Apple's 10.75 pt tip, so a side tip makes it a fraction wide; the glass and edge line reach the next pixel, where
  /// at the exact size they stopped 0.25 pt short and drew the right edge's line over two pixels (the password
  /// generator's and the extension ghosts' popovers). The content's cut stays at the exact shape (`bubblePath`).
  private func drawnSize(_ size: CGSize) -> CGSize {
    let scale = self.scale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    return CGSize(width: Pixel.round(size.width, scale: scale), height: Pixel.round(size.height, scale: scale))
  }

  /// The page rows' emboss light on the body (`EmbossedEdges.drawLight`, `Emboss`'s picture), none where the tip
  /// joins it: the tip's area and a 3 pt line round it taken out (a line across the tip's base, or a corner arc inside a
  /// corner tail's glass). A picture, drawn when the bubble's shape changes.
  private func bakeLight(shape: PopoverBubbleShape, size: CGSize) {
    let scale = self.scale ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let rect = CGRect(origin: .zero, size: size)
    let bodyRect = PopoverBubbleShape.body(of: shape, in: rect)
    let pixelsW = Int((size.width * scale).rounded(.up)), pixelsH = Int((size.height * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0,
          // Not kept by Emboss: a popover's size is its own, and this picture is drawn into the frame's own below.
          let image = Emboss.lightImage(size: bodyRect.size, cornerRadius: shape.cornerRadius, dark: dark, scale: scale, cached: false),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      light.contents = nil
      light.sublayers = nil
      return
    }
    // Top-down points.
    context.translateBy(x: 0, y: CGFloat(pixelsH))
    context.scaleBy(x: scale, y: -scale)
    // The light's picture is top-down already: drawn upright into the top-down space.
    context.saveGState()
    context.translateBy(x: bodyRect.minX, y: bodyRect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: bodyRect.size))
    context.restoreGState()
    context.setBlendMode(.clear)
    let tip = shape.tipArea(in: rect)
    context.addPath(tip)
    context.fillPath()
    context.addPath(tip)
    context.setLineWidth(3)
    context.strokePath()
    // Only the bands the light lies in, each a picture of its own: the rest of the frame's picture is clear.
    light.contents = nil
    guard let picture = context.makeImage() else {
      light.sublayers = nil
      return
    }
    light.sublayers = Self.lightBands(picture, body: bodyRect, cornerRadius: shape.cornerRadius, scale: scale).map { band in
      let layer = CALayer()
      layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "contentsScale": NSNull()]
      layer.frame = CGRect(x: band.rect.minX / scale, y: band.rect.minY / scale, width: band.rect.width / scale,
                           height: band.rect.height / scale)
      layer.contentsScale = scale
      layer.contents = band.image
      return layer
    }
  }

  /// The frame's light picture cut to the two bands the light lies in (`Emboss.lightPath`: up the right side from the
  /// middle of the bottom-right corner's curve, round the top-right corner, along the top to the middle of the top-left
  /// one): along the body's top, and down its right side under that, each as deep as half the corner radius and 2 pt more
  /// (a corner's middle is 0.29 of the radius in), and a pixel more each way. Rects in the picture's pixels, top-down,
  /// apart from each other; copied out byte for byte, so the whole picture can go (a twentieth of its bytes at the model
  /// menu's size).
  private static func lightBands(_ picture: CGImage, body: CGRect, cornerRadius: CGFloat, scale: CGFloat) -> [(rect: CGRect, image: CGImage)] {
    let w = picture.width, h = picture.height
    let depth = cornerRadius / 2 + 2
    let top0 = max(0, Int((body.minY * scale).rounded(.down)) - 1)
    let top1 = min(h, Int(((body.minY + depth) * scale).rounded(.up)) + 1)
    let right0 = max(0, Int(((body.maxX - depth) * scale).rounded(.down)) - 1)
    let rects = [CGRect(x: 0, y: top0, width: w, height: top1 - top0), CGRect(x: right0, y: top1, width: w - right0, height: h - top1)]
    guard let space = picture.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
    return rects.compactMap { rect in
      guard rect.width > 0, rect.height > 0, let crop = picture.cropping(to: rect),
            let context = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
      context.setBlendMode(.copy)
      context.draw(crop, in: CGRect(origin: .zero, size: rect.size))
      return context.makeImage().map { (rect, $0) }
    }
  }

  /// Increase Contrast's veil and edge, on our glass (`MaxGlassRim.drawn`), in the look's colors.
  private func applyContrast() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let look = MaxGlassRimView.drawsNow
      ? MaxGlassContrastLook.make(increase: increaseContrast, dark: dark, reduceTransparency: reduceTransparency) : nil
    veil.fillColor = look?.veil
    veil.isHidden = look?.veil == nil
    edge.isHidden = look == nil
    if let look {
      edge.strokeColor = look.edge
      // The inner half of a stroke twice as wide: the whole edge inside the bubble.
      edge.lineWidth = look.edgeWidth * 2
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    let now = ColorMath.isDark(effectiveAppearance)
    guard now != dark, let placed, let shape else { return }
    apply(placed, shape: shape, body: body, dark: now, scale: scale ?? window?.backingScaleFactor ?? 2)
  }

  override func layout() {
    super.layout()
    guard let layout = placed, let bubblePath else { return }
    let size = layout.frame.size
    let bounds = CGRect(origin: .zero, size: size)
    let drawn = CGRect(origin: .zero, size: drawnSize(size))
    let drawnPath = shape.map { $0.path(in: drawn) } ?? bubblePath
    let t = DewPopoverLayout.tipStyle.length
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // The glass, rim and the layers over and under the content fill the window's view: AppKit puts the
    // window on whole points (320.75 pt wide → 321), and its view takes the window's size (`DewPopover.place`).
    // The clip keeps the bubble's own size.
    for view in [glassHost, veilView, rim, overlay] as [NSView] where view.frame != self.bounds { view.frame = self.bounds }
    // The glass fills its host, cut there to the bubble at the host's (whole-point) size, as its own cut was.
    if glass.frame != glassHost.bounds { glass.frame = glassHost.bounds }
    glassMask.frame = glassHost.bounds
    glassMask.path = shape.map { $0.path(in: glassHost.bounds) } ?? bubblePath
    clip.frame = bounds
    veil.frame = bounds
    veil.path = bubblePath
    // The content's cut: the bubble's exact outline, top-down as the clip (a flipped layer-backed view) lies.
    mask.frame = clip.bounds
    mask.path = bubblePath
    light.frame = drawn
    edge.frame = drawn
    edge.path = drawnPath
    edgeClip.frame = drawn
    edgeClip.path = drawnPath
    CATransaction.commit()
    // The body is the bubble without its tip; the content's fill reaches into the tip (`popoverFill`'s bleed).
    let origin: CGPoint = switch layout.side {
    case .top: CGPoint(x: 0, y: t)
    case .leading: CGPoint(x: t, y: 0)
    case .bottom, .trailing: .zero
    }
    // On whole pixels: the tip is 10.75 pt long, and content 10.75 pt in drew every glyph and line of an AppKit popover
    // over two pixels, lighter (the "…" list's icons and divider).
    let scale = window?.backingScaleFactor ?? 2
    content?.frame = CGRect(origin: CGPoint(x: Pixel.round(origin.x, scale: scale), y: Pixel.round(origin.y, scale: scale)),
                            size: body)
  }

  /// The bubble as placed, for the E2E check beside its tip (`PopoverGlassProbe.tipCheck`), in this view's top-down
  /// points: the tip's side, the bubble's size, a spot inside the tip by its base and one in the body's middle (the
  /// popover is drawn there), and the strips along the tip's side outside the bubble, either side of the tip and clear of
  /// the body's corners (nothing of it is drawn there; a glass cut the other way up covered them: the + menu's, 0.0.156).
  func tipCheck() -> (side: PopoverEdge, size: CGSize, inTip: CGRect, middle: CGRect, strips: [CGRect])? {
    guard let placed, let shape else { return nil }
    let size = placed.frame.size
    let t = DewPopoverLayout.tipStyle.length
    let r = shape.cornerRadius
    let rect = CGRect(origin: .zero, size: size)
    let tipBox = shape.tipArea(in: rect).boundingBox
    let tip = tipBox.insetBy(dx: -4, dy: -4)
    let along = CGRect(x: r + 2, y: r + 2, width: size.width - 2 * r - 4, height: size.height - 2 * r - 4)
    let band: CGRect = switch placed.side {
    case .bottom: CGRect(x: along.minX, y: size.height - t + 2, width: along.width, height: t - 3)
    case .top: CGRect(x: along.minX, y: 1, width: along.width, height: t - 3)
    case .leading: CGRect(x: 1, y: along.minY, width: t - 3, height: along.height)
    case .trailing: CGRect(x: size.width - t + 2, y: along.minY, width: t - 3, height: along.height)
    }
    // A tip by a corner leaves no room on that side: no strip there (a negative length would read as a positive one).
    let pieces: [CGRect] = switch placed.side {
    case .top, .bottom: [CGRect(x: band.minX, y: band.minY, width: max(0, tip.minX - band.minX), height: band.height),
                         CGRect(x: tip.maxX, y: band.minY, width: max(0, band.maxX - tip.maxX), height: band.height)]
    case .leading, .trailing: [CGRect(x: band.minX, y: band.minY, width: band.width, height: max(0, tip.minY - band.minY)),
                               CGRect(x: band.minX, y: tip.maxY, width: band.width, height: max(0, band.maxY - tip.maxY))]
    }
    // Inside the tip, by its base (where it is widest), away from its edges.
    let inTip: CGRect = switch placed.side {
    case .bottom: CGRect(x: tipBox.midX - 2, y: tipBox.minY + 1, width: 4, height: 3)
    case .top: CGRect(x: tipBox.midX - 2, y: tipBox.maxY - 4, width: 4, height: 3)
    case .leading: CGRect(x: tipBox.maxX - 4, y: tipBox.midY - 2, width: 3, height: 4)
    case .trailing: CGRect(x: tipBox.minX + 1, y: tipBox.midY - 2, width: 3, height: 4)
    }
    let body = PopoverBubbleShape.body(of: shape, in: rect)
    return (placed.side, size, inTip, CGRect(x: body.midX - 8, y: body.midY - 8, width: 16, height: 16),
            pieces.filter { $0.width >= 4 && $0.height >= 4 })
  }

  /// The popover's own color on the clip, under the content and in the bubble's exact cut, over the tip too
  /// (`DewPopoverFill.paint`): the only place the clip is painted.
  func paint(_ color: CGColor?) {
    guard let layer = clip.layer else { return }
    if layer.backgroundColor != color { layer.backgroundColor = color }
  }

  /// The frame view of the popover `view` is in, if it is in one.
  static func holding(_ view: NSView) -> DewPopoverFrameView? {
    var next = view.superview
    while let current = next {
      if let frame = current as? DewPopoverFrameView { return frame }
      next = current.superview
    }
    return nil
  }

  /// Whether `point` (in the window) is on the bubble.
  func bubbleContains(_ point: NSPoint) -> Bool {
    guard let bubblePath else { return false }
    return bubblePath.contains(convert(point, from: nil))
  }

  /// Clicks in the room outside the bubble go nowhere (and close it, `DewPopover.mouseDown`).
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let superview else { return nil }
    return bubbleContains(superview.convert(point, to: nil)) ? super.hitTest(point) : nil
  }
}

/// The bubble's clip: flipped, as the app's content views expect; its layer carries the popover's own color (painted
/// only by its frame view, `DewPopoverFrameView.paint`).
final class DewPopoverClipView: NSView {
  override var isFlipped: Bool { true }
}

/// A layer-backed view for the bubble's own layers: flipped, never takes a click, nothing in VoiceOver's tree.
final class DewPopoverLayerView: NSView {
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func isAccessibilityElement() -> Bool { false }
}

/// The bubble's shadow window (`DewBubbleShadowWindow`): borderless, see-through, under the bubble's own, never takes a
/// click. Its picture is the page rows' shadow round the bubble (`EmbossedEdges`, `Emboss`'s numbers), outside it
/// only, baked when the bubble's shape, look or scale changes.
final class DewBubbleShadowWindow: NSPanel {
  private let host = DewPopoverLayerView()
  /// Black, as much of it as `coverage` (its mask) says.
  private let picture = CALayer()
  /// The shadow's coverage (`bake`): an alpha-only picture, a quarter of the bytes of a color one.
  private let coverage = CALayer()
  private struct Drawn: Equatable {
    var shape: PopoverBubbleShape
    var size: CGSize
    var dark: Bool
    var scale: CGFloat
  }
  private var drawn: Drawn?

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    animationBehavior = .none
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .transient]
    setAccessibilityElement(false)
    picture.actions = ["bounds": NSNull(), "position": NSNull()]
    picture.backgroundColor = CGColor(gray: 0, alpha: 1)
    coverage.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "contentsScale": NSNull()]
    picture.mask = coverage
    host.layer?.addSublayer(picture)
    contentView = host
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// Its popover closed: its picture let go (baked again as it shows).
  func forget() {
    drawn = nil
    coverage.contents = nil
  }

  /// Exactly round the bubble: macOS kept it below the menu bar, 20 pt off the bubble near the screen's top.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

  /// Round `bubble` (screen points), `margin` out on every side.
  func show(_ shape: PopoverBubbleShape, bubble: CGRect, margin: CGFloat, dark: Bool, scale: CGFloat) {
    let frame = bubble.insetBy(dx: -margin, dy: -margin)
    if self.frame != frame { setFrame(frame, display: false) }
    let now = Drawn(shape: shape, size: bubble.size, dark: dark, scale: scale)
    if now != drawn {
      drawn = now
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      coverage.contents = Self.bake(shape: shape, size: bubble.size, margin: margin, dark: dark, scale: scale)
      coverage.contentsScale = scale
      CATransaction.commit()
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.frame = CGRect(origin: .zero, size: frame.size)
    coverage.frame = picture.bounds
    CATransaction.commit()
  }

  /// The bubble at the shadow's black, moved 0.75 pt right and 1.25 pt down, blurred 1.5 pt (a Gaussian, as
  /// `Emboss`'s), times what's outside the bubble; top-down, `margin` round it: as coverage, an alpha-only picture.
  /// alpha = round(clamp(shadow × (1 − inside) × 255)), worked out in two Float planes in place with vDSP: byte for byte
  /// the alpha the color picture had (checked over every tip side, sizes up to 520 × 610 pt, light and dark, 1x and 2x),
  /// and the same on screen as its mask over black.
  private static func bake(shape: PopoverBubbleShape, size: CGSize, margin: CGFloat, dark: Bool, scale: CGFloat) -> CGImage? {
    let pixelsW = Int(((size.width + 2 * margin) * scale).rounded(.up))
    let pixelsH = Int(((size.height + 2 * margin) * scale).rounded(.up))
    guard pixelsW > 0, pixelsH > 0, scale > 0 else { return nil }
    let count = pixelsW * pixelsH
    let n = vDSP_Length(count)
    let bubble = CGRect(x: margin, y: margin, width: size.width, height: size.height)
    /// `path` filled at `alpha` into an 8-bit plane, then into `floats` as 0…1 (Float(byte) / 255).
    func coverage(_ path: CGPath, alpha: CGFloat, into floats: inout [Float]) -> Bool {
      var plane = [UInt8](repeating: 0, count: count)
      let drawn = plane.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
        context.translateBy(x: 0, y: CGFloat(pixelsH))
        context.scaleBy(x: scale, y: -scale)
        context.setAlpha(alpha)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(path)
        context.fillPath()
        return true
      }
      guard drawn else { return false }
      var d: Float = 255
      floats.withUnsafeMutableBufferPointer { f in
        guard let out = f.baseAddress else { return }
        vDSP_vfltu8(plane, 1, out, 1, n)
        vDSP_vsdiv(out, 1, &d, out, 1, n)
      }
      return true
    }
    var shadow = [Float](repeating: 0, count: count), outside = [Float](repeating: 0, count: count)
    guard coverage(shape.path(in: bubble.offsetBy(dx: 0.75, dy: 1.25)), alpha: dark ? 0.45 : 0.115, into: &shadow),
          coverage(shape.path(in: bubble), alpha: 1, into: &outside) else { return nil }
    Emboss.gaussianBlur(&shadow, width: pixelsW, height: pixelsH, sigma: Float(1.5 * scale))
    var alpha = [UInt8](repeating: 0, count: count)
    var minus: Float = -1, one: Float = 1, d: Float = 255, lo: Float = 0, hi: Float = 255, half: Float = 0.5
    outside.withUnsafeMutableBufferPointer { o in
      guard let outside = o.baseAddress else { return }
      // 1 − inside: −inside, then + 1.
      vDSP_vsmul(outside, 1, &minus, outside, 1, n)
      vDSP_vsadd(outside, 1, &one, outside, 1, n)
      shadow.withUnsafeMutableBufferPointer { sh in
        guard let shadow = sh.baseAddress else { return }
        // × (1 − inside), × 255, clamped to 0…255, + 0.5, then toward zero (all ≥ 0): rounded half away from zero.
        vDSP_vmul(shadow, 1, outside, 1, shadow, 1, n)
        vDSP_vsmul(shadow, 1, &d, shadow, 1, n)
        vDSP_vclip(shadow, 1, &lo, &hi, shadow, 1, n)
        vDSP_vsadd(shadow, 1, &half, shadow, 1, n)
        alpha.withUnsafeMutableBufferPointer { a in
          if let alpha = a.baseAddress { vDSP_vfixu8(shadow, 1, alpha, 1, n) }
        }
      }
    }
    return alpha.withUnsafeMutableBytes { bytes in
      CGContext(data: bytes.baseAddress, width: pixelsW, height: pixelsH, bitsPerComponent: 8, bytesPerRow: pixelsW,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)?.makeImage()
    }
  }
}

/// `dewPopoverFallbackFill()`: a popover's content that has no fill of its own (`popoverFill`) on the frame's frost in
/// the theme's background color, at the frame's glass fill (`DewPopoverFill.Rule.frost`, painted by the popover over
/// the whole bubble, the tip too), as every Dew popover on our glass has one (the agents panel's).
@MainActor
final class DewPopoverFallbackFill: NSView {
  let content: NSView
  private let app: AppState?
  private var observation: StateObservation?
  /// The theme's background and the frame's glass fill in each look, as the observation last read them (`layout()`
  /// reads only these). With no theme (`app` nil), the window's background color at the plain glass fill.
  private struct Look: Equatable {
    var background: NSColor
    var light: Double
    var dark: Double
    @MainActor init(_ palette: Palette?) {
      background = palette?.background ?? .windowBackgroundColor
      light = palette?.frameGlassFillOpacity(dark: false) ?? Palette.glassFillOpacity(dark: false)
      dark = palette?.frameGlassFillOpacity(dark: true) ?? Palette.glassFillOpacity(dark: true)
    }
  }
  private var look: Look

  /// `content` on the frost in `app`'s theme, or with no theme when `app` is nil.
  init(_ content: NSView, app: AppState?) {
    look = Look(app?.palette)
    self.content = content
    self.app = app
    super.init(frame: content.frame)
    addSubview(content)
    guard let app else { return }
    observation = StateObservation(value: { [weak app] in app.map { Look($0.palette) } }, changed: { [weak self] _ in
      guard let self else { return }
      self.look = Look(self.app?.palette)
      self.needsLayout = true
    })
  }

  /// A popover's content controller with `content` on the frost (`dewPopover`'s for content with no fill of its own),
  /// sized as `content` is now.
  static func controller(_ content: NSView, app: AppState) -> NSViewController {
    let controller = NSViewController()
    controller.view = DewPopoverFallbackFill(content, app: app)
    return controller
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var fittingSize: NSSize { content.fittingSize }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    content.frame = bounds
    DewPopoverFill.paint(.frost, DewPopoverFill.Colors(background: look.background, light: look.light, dark: look.dark),
                         under: self, appearance: effectiveAppearance)
  }
}

/// A view that takes no clicks: the shared tests' anchor spots.
final class DewPassthroughView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A popover's own color (its content's, or the frost for content with none): painted by its frame view on the
/// bubble's clip, under the content and in the bubble's exact cut, over the tip too. A content names its rule and
/// colors at the moments it always painted (its layout, an observation, its opening), and nothing but the frame view
/// paints the clip. Each site keeps its own rule, colors, appearance and moments, the same on every macOS.
@MainActor
enum DewPopoverFill {
  enum Rule: Equatable, Sendable {
    /// The background at its glass fill, on every macOS (`dewPopover`'s frost: the fallback, the "…" list).
    case frost
    /// The background with nothing see-through, on every macOS (a menu list, design rule K12).
    case solid
  }

  /// What a rule reads: the background and its glass fill in light and dark.
  struct Colors: Equatable {
    var background: NSColor
    var light: Double
    var dark: Double

    init(background: NSColor, light: Double, dark: Double) {
      self.background = background
      self.light = light
      self.dark = dark
    }

    /// The theme's background at the frame's glass fill (`Palette.frameGlassFillOpacity`).
    @MainActor init(_ palette: Palette) {
      self.init(background: palette.background, light: palette.frameGlassFillOpacity(dark: false),
                dark: palette.frameGlassFillOpacity(dark: true))
    }

    @MainActor init(_ colors: PaletteColors) {
      self.init(background: colors.background, light: colors.frameGlassFillOpacity(dark: false),
                dark: colors.frameGlassFillOpacity(dark: true))
    }
  }

  /// `rule`'s color in light or dark.
  static func color(_ rule: Rule, _ colors: Colors, dark: Bool) -> NSColor {
    switch rule {
    case .frost: return colors.background.opacity(dark ? colors.dark : colors.light)
    case .solid: return colors.background.withAlphaComponent(1)
    }
  }

  /// Paints `rule` on the popover holding `content` (its frame view), resolved in `appearance` (the frame view's when
  /// nil). A content not in a popover yet paints nothing: the popover lays its content view out again when it takes it in,
  /// and a painter deeper in that was laid out before (the mini list, the translator) lays itself out on moving to a window.
  static func paint(_ rule: Rule, _ colors: Colors, under content: NSView, appearance: NSAppearance? = nil) {
    guard let frame = DewPopoverFrameView.holding(content) else { return }
    let appearance = appearance ?? frame.effectiveAppearance
    frame.paint(color(rule, colors, dark: ColorMath.isDark(appearance)).cgColor(in: appearance))
  }
}
