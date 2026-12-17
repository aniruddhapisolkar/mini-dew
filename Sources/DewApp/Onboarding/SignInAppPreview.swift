import AppKit
import CoreImage
import DewCore
import QuartzCore

// The app picture on the sign-in and setup card: the app's window rebuilt from its parts at their real sizes, drawn at
// full size (`SetupPreviewSpec.windowSize`, 880 × 860) and scaled to fit, on glass.
//
// How it's drawn: the window is a tree of Core Animation layers in the window's own points, scaled as a whole, so the
// intro's 60/120 Hz reveal only sets layer opacity, transforms and filters. Apple's glass can't sit inside a scaled
// layer tree, so each glass shape (Lazy Search, the toast, macOS's prompt) is a view of its own in the stack at its
// scaled place, with what it shows drawn above its fill. A spec change is diffed by identity (each part by its place),
// so what changes moves, recolours, fades in or out on the change's animation (`AnimationTransaction.current`).

// MARK: - The card's app picture

/// The app on the sign-in and setup card: the window (`PreviewWindow`) at `SetupPreviewSpec.windowSize`, scaled to fit,
/// centered in what it's given, on the sign-in's glass (16 × scale corners: the panel glass filled with the static
/// background, its rim, the floating panel's faint shadow) with Magic's tint over it. The whole comes in with the
/// intro's `.preview` reveal. Hidden from VoiceOver and from clicks.
///
/// `spec` set under an animation (`withAppAnimation`, `AnimationTransaction.current`) moves the parts that change on
/// it.
@MainActor
class SetupAppPreview: NSView {
  let app: AppState
  var spec: SetupPreviewSpec {
    didSet {
      guard spec != oldValue else { return }
      let animation = AnimationTransaction.current
      windowView.spec = spec
      updateTint(animation)
      if spec.focus != oldValue.focus {
        // The zoom moves with the page's change, as the window's other parts do.
        zoomMotion = (animation, true)
        needsLayout = true
      }
    }
  }

  /// A change of `spec.focus` still to be laid out, and its animation (nil: at once).
  private var zoomMotion: (animation: Animation?, pending: Bool) = (nil, false)
  /// Bumped by each zoom, so an older zoom's end doesn't take the cut off a later one.
  private var zoomCount = 0

  /// Where the sign-in card's intro has brought the picture (`.shown` on the setup; the sign-in's picture follows the
  /// intro, `SignInAppPreview`).
  var reveal = SignInCardReveal.shown {
    didSet {
      guard reveal != oldValue else { return }
      windowView.reveal = reveal
      applyReveal()
    }
  }

  /// The intro's clock moves the picture (the sign-in card's).
  fileprivate var followsIntro = false
  private var scope: SignInIntroScope?

  /// Glass and window together: what the `.preview` reveal fades, moves, scales and blurs.
  private let holder = PreviewFlipped()
  /// The floating panel's shadow round the window: the setup's chained (`glassPanel`); the sign-in card's, which the
  /// first-launch intro reveals, side by side (`glassPanelIntro`).
  private let shadowView: CardShadow
  private let glass: PanelGlass
  /// Magic's tint over the glass.
  private let overGlass = PreviewFlipped()
  private let tint = StillShapeLayer()
  /// Personal: the Custom theme's own frame (its gradient), as the window draws it.
  private let customFrame = StillGradientLayer()
  private let windowView: PreviewWindow
  /// The window's frame, cut to its rounded corners: the window drawn larger inside it when the spec has a `focus`.
  private let zoomClip = PreviewFlipped()
  private var applied: IntroRevealState?

  init(app: AppState, spec: SetupPreviewSpec, shadowStyle: CardShadow.Style = .glassPanel) {
    self.app = app
    self.spec = spec
    shadowView = CardShadow(style: shadowStyle)
    glass = PanelGlass(app: app)
    windowView = PreviewWindow(app: app, spec: spec)
    super.init(frame: .zero)
    wantsLayer = true
    holder.wantsLayer = true
    holder.layerUsesCoreImageFilters = true
    addSubview(holder)
    holder.addSubview(shadowView)
    glass.fillColor = .staticBackground
    holder.addSubview(glass)
    overGlass.wantsLayer = true
    tint.fillColor = nil
    overGlass.layer?.addSublayer(tint)
    tint.opacity = spec.frameTint == nil ? 0 : 1
    customFrame.opacity = spec.customTheme == nil ? 0 : 1
    customFrame.masksToBounds = true
    customFrame.cornerCurve = .continuous
    overGlass.layer?.insertSublayer(customFrame, below: tint)
    holder.addSubview(overGlass)
    zoomClip.wantsLayer = true
    zoomClip.layer?.cornerCurve = .continuous
    holder.addSubview(zoomClip)
    zoomClip.addSubview(windowView)
    setAccessibilityElement(false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }

  /// The six favorite places as drawn, in this view's points (Pick your apps' drop targets), where the zoom ends.
  var favoritePlaceFrames: [CGRect] {
    layoutSubtreeIfNeeded()
    return (0..<BrowserLibrary.defaultFavoriteLimit).map { windowView.convert(windowView.favoritePlaceFrame($0), to: self) }
  }

  /// The window's points to this view's, where the zoom ends: a pinned page drawn over a place at its size.
  var favoriteScale: CGFloat {
    layoutSubtreeIfNeeded()
    return windowView.scale
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    scope?.cancel()
    scope = nil
    guard window != nil, followsIntro else { return }
    scope = SignInIntroScope(app: app) { [weak self] reveal, _ in self?.reveal = reveal }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    updateTint(nil)
  }

  override func layout() {
    super.layout()
    let size = SetupPreviewSpec.windowSize
    let scale = max(0.0001, min(bounds.width / size.width, bounds.height / size.height))
    let w = size.width * scale, h = size.height * scale
    // `.frame(width:height:)` round the scaled window: centered in what it's given.
    holder.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    let local = holder.bounds
    let radius = 16 * scale
    shadowView.frame = local
    shadowView.show([CardShadow.Card(rect: local, cornerRadius: radius, coverRadius: radius)], animation: nil)
    glass.frame = local
    glass.cornerRadius = radius
    overGlass.frame = local
    // Zoomed on `spec.focus` (Pick your apps): the window drawn larger, moved so the focus fills the same frame, cut to
    // its corners.
    let focus = spec.focus ?? CGRect(origin: .zero, size: size)
    let zoom = min(size.width / focus.width, size.height / focus.height)
    zoomClip.frame = local
    let shownFrame = windowView.layer?.frame
    windowView.frame = CGRect(x: -focus.minX * scale * zoom, y: -focus.minY * scale * zoom, width: w * zoom, height: h * zoom)
    windowView.scale = scale * zoom
    // Cut only while zoomed (and while a zoom moves): the sign-in intro's page rises from a little past the window's
    // foot.
    let zoomAnimation = zoomMotion.pending ? zoomMotion.animation : nil
    let zooming = animateZoom(from: shownFrame, animation: zoomAnimation)
    zoomMotion = (nil, false)
    zoomClip.layer?.masksToBounds = spec.focus != nil || zooming
    zoomClip.layer?.cornerRadius = spec.focus == nil && !zooming ? 0 : radius
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let path = Shapes.continuous(local, radius: radius)
    tint.frame = local
    tint.path = path
    customFrame.frame = local
    customFrame.cornerRadius = radius
    CATransaction.commit()
    updateTint(nil)
    applied = nil
    applyReveal()
  }

  /// The zoom's change on `animation` (`scaleEffect(scale × zoom, anchor: .topLeading)` with its `offset`): the window,
  /// drawn at its new size, starts transformed to where it showed (`from`, its layer's frame then) and moves to its place.
  /// True while it moves; the cut comes off (unzoomed) when it ends.
  private func animateZoom(from shown: CGRect?, animation: Animation?) -> Bool {
    guard let layer = windowView.layer else { return false }
    let identity = NSValue(caTransform3D: CATransform3DIdentity)
    let to = layer.frame
    guard let animation, AnimationPolicy.app.enabled, let shown, shown.width > 0, to.width > 0, shown != to else {
      LayerMotion.replace(layer, "transform", to: identity, animation: nil)
      return false
    }
    // Where it shows now (a zoom under way: its presentation), as a frame in the clip's layer.
    let current = layer.presentation().map { $0.frame } ?? shown
    let from = current.width > 0 ? current : shown
    let k = from.width / to.width
    // Each point x of the new frame shows at from.min + k (x - to.min); as a transform about the layer's anchor point.
    let anchor = CGPoint(x: layer.anchorPoint.x * to.width, y: layer.anchorPoint.y * to.height)
    let position = CGPoint(x: to.minX + anchor.x, y: to.minY + anchor.y)
    let tx = from.minX + k * anchor.x - position.x, ty = from.minY + k * anchor.y - position.y
    let start = CATransform3DConcat(CATransform3DMakeScale(k, k, 1), CATransform3DMakeTranslation(tx, ty, 0))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.removeAnimation(forKey: "dew.transform")
    layer.transform = start
    CATransaction.commit()
    LayerMotion.replace(layer, "transform", to: identity, animation: animation)
    zoomCount &+= 1
    let count = zoomCount
    // motion: the cut stays on until the zoom has settled (its own curve's length)
    DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.zoomCount == count, self.spec.focus == nil else { return }
        self.zoomClip.layer?.masksToBounds = false
        self.zoomClip.layer?.cornerRadius = 0
      }
    }
    return true
  }

  /// Magic: the window's glass takes the page's color (faded in and out, recoloured, on the spec's animation).
  private func updateTint(_ animation: Animation?) {
    let appearance = effectiveAppearance
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    // Only what changed (an update that changes nothing never cuts a motion short).
    if let color = spec.frameTint {
      let fill = color.nsColor.cgColor(in: appearance)
      if tint.fillColor.map({ !CFEqual($0, fill) }) ?? true {
        LayerMotion.replace(tint, "fillColor", to: fill, animation: tint.opacity > 0 ? animation : nil)
      }
    }
    let shown: Float = spec.frameTint == nil ? 0 : 1
    if tint.opacity != shown { LayerMotion.set(tint, "opacity", to: CGFloat(shown), animation: animation) }
    if let theme = spec.customTheme {
      let dark = ColorMath.isDark(appearance)
      let themeDark = theme.appearance == .auto ? dark : theme.appearance == .dark
      let colors = (theme.frameGradient(dark: themeDark) ?? [theme.frameColor(dark: themeDark)]).map { NSColor.theme($0).cgColor }
      customFrame.colors = colors.count > 1 ? colors : colors + colors
    }
    let custom: Float = spec.customTheme == nil ? 0 : 1
    if customFrame.opacity != custom { LayerMotion.set(customFrame, "opacity", to: CGFloat(custom), animation: animation) }
    CATransaction.commit()
  }

  private func applyReveal() {
    let state = reveal.state(.preview)
    guard state != applied else { return }
    applied = state
    SignInReveal.apply(state, to: holder)
  }
}

/// The app on the sign-in card: the example profile's window
/// (`SetupPreviewSpec.example`), following the first-launch intro (`app.signInIntro`). The sidebar a new account gets:
/// the workspace row and the Pinned section with Classic sidebar off (the default for new accounts), the column with it
/// on.
@MainActor
final class SignInAppPreview: SetupAppPreview {
  /// Follows the switch while the card is up (a check-in can bring the account's flag, as setup's picture does).
  private var classic: StateObservation?

  init(app: AppState) {
    var spec = SetupPreviewSpec.example
    spec.workspaceRow = app.preferences.pinnedSectionEnabled
    super.init(app: app, spec: spec, shadowStyle: .glassPanelIntro)
    followsIntro = true
    classic = StateObservation(value: { [weak app] in app?.preferences.pinnedSectionEnabled ?? true }, changed: { [weak self] _ in
      guard let self else { return }
      self.spec.workspaceRow = self.app.preferences.pinnedSectionEnabled
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

// MARK: - The preview's colors

/// The preview's colors, by appearance (SignInAppPreview.swift's `PreviewTheme`).
@MainActor
struct PreviewTheme {
  let dark: Bool
  var text: NSColor { dark ? .white.withAlphaComponent(0.88) : .black.withAlphaComponent(0.85) }
  var muted: NSColor { dark ? .white.withAlphaComponent(0.45) : .black.withAlphaComponent(0.42) }
  var icon: NSColor { dark ? .white.withAlphaComponent(0.6) : .black.withAlphaComponent(0.55) }
  /// The selected page's embossed pill and the lit workspace (the accent from the page: Airbnb's rose).
  var selected: NSColor { dark ? NSColor(srgbRed: 0.36, green: 0.19, blue: 0.23, alpha: 1) : NSColor(srgbRed: 0.98, green: 0.84, blue: 0.86, alpha: 1) }
  var tile: NSColor { dark ? NSColor(srgbRed: 37 / 255, green: 38 / 255, blue: 44 / 255, alpha: 1) : .white.withAlphaComponent(0.72) }
  var folderCard: NSColor { dark ? .white.withAlphaComponent(0.05) : .black.withAlphaComponent(0.045) }
  var page: NSColor { dark ? NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1) : .white }
  var pageBar: NSColor { dark ? NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1) : NSColor(srgbRed: 0.965, green: 0.96, blue: 0.955, alpha: 1) }

  /// The setup's paper and ink (SetupPieces.swift's `SetupColors.paper` / `.ink`: the card's static backgrounds).
  static let paper = BrandColor.zero.nsColor(dark: false)
  static let ink = BrandColor.zero.nsColor(dark: true)
  /// The brand's fig (`SetupColors.fig`, `SignInCardColors.fig`), its light value.
  static let fig = BrandColor.fig.nsColor(dark: false)
}

/// A shadow's "down" in the preview's layers: the sign of `shadowOffset.height` that falls below a layer in the app's
/// flipped layer trees. One place, so it can be turned if a capture shows it the wrong way.
enum PreviewShadow {
  static let down: CGFloat = 1
}

// MARK: - The window

/// The app window at its real size, as `spec` says: the title bar's row (the app's own stoplights, the sidebar toggle,
/// Ask Dew), the workspaces (38 pt tiles 44 apart, the current one lit, then "+"), the favorites (two rows
/// of three, `FavoriteGrid`; an empty place a carved well, or a "+" waiting for a pick), the workspace's title and pages
/// (folders among them, on their carved cards), the page card (its top bar and the site's picture, or Dew's new page,
/// nothing on it), then what a step marks on it: Lazy Search over the window, a glass toast ("Imported from Arc"), the
/// rings and their badges, macOS's default-browser prompt; while the real prompt is up, the window blurred under the
/// note to answer it.
///
/// Drawn from its top left at `scale`; its frame is the owner's (the setup's look tiles clip it). Light or dark as its
/// appearance (`effectiveAppearance`: set `appearance` to draw it in one). Each part comes in with the intro's reveal
/// (`reveal`, `IntroPart`).
///
/// Not built yet: the intro's `.page` reveal doesn't move the new page's veil (the sign-in's page is always
/// the picture, so the intro never shows them).
@MainActor
final class PreviewWindow: NSView {
  private let app: AppState
  var spec: SetupPreviewSpec {
    didSet {
      guard spec != oldValue else { return }
      followAdDemo(from: oldValue)
      observe()
      if window != nil, bounds.width > 0 { build(AnimationTransaction.current) } else { needsBuild = true; needsLayout = true }
    }
  }

  /// The window's points to the view's (the picture's scale).
  var scale: CGFloat = 1 {
    didSet {
      guard scale != oldValue else { return }
      needsBuild = true
      needsLayout = true
    }
  }

  var reveal = SignInCardReveal.shown {
    didSet {
      guard reveal != oldValue else { return }
      applyReveal()
    }
  }

  /// The sidebar's page column: the window's default sidebar less the workspace column and its margins.
  static let columnWidth: CGFloat = 247
  /// The workspace row (`SetupPreviewSpec.workspaceRow`): no column, so the sidebar's parts start 52 pt further left and
  /// are as much wider, and 2 pt lower (`TabColumnView`: the favorites don't center on the first tile).
  private var row: Bool { spec.workspaceRow }
  private var dx: CGFloat { row ? -SetupPreviewSpec.workspaceColumnRoom : 0 }
  /// Sidebar artwork is laid out relative to the original 46 pt band.
  private var bandOffset: CGFloat { Metrics.topBarHeight - 46 }
  private var dy: CGFloat { bandOffset + (row ? 2 : 0) }
  private var barHeight: CGFloat { Metrics.topBarHeight - Metrics.appMargin }
  private var barCenter: CGFloat { Metrics.appMargin + barHeight / 2 - Metrics.topBarRowLift }
  private var columnWidth: CGFloat { Self.columnWidth - dx }
  /// The sidebar on the right (`SetupPreviewSpec.sidebarOnRight`): the page on the window's left, 8 pt in; the sidebar's
  /// page column (favorites, title, rows, foot, its toolbar icons) `sx` further right, 9 pt from the page; the workspace
  /// column on the outer edge, 11 pt in (`wsX`), as the app mirrors it. The stoplights follow the sidebar.
  private var right: Bool { spec.sidebarOnRight }
  private var sx: CGFloat { right ? (row ? 564 : 513) : 0 }
  private var wsX: CGFloat { right ? SetupPreviewSpec.windowSize.width - 11 - Metrics.workspaceTileSize : 11 }
  /// Where the page card is: `pageFrame`, or on the window's left with the sidebar on the right, or across the strip's
  /// window (`stripPageRect`).
  private var pageRect: CGRect {
    if let edge = spec.strip { return Self.stripPageRect(edge) }
    return right ? Self.pageFrame.offsetBy(dx: 8 - Self.pageFrame.minX, dy: 0) : Self.pageFrame
  }
  /// The page card with the strip (`SetupPreviewSpec.strip`), in `stripWindowSize`: the window's width less its margins
  /// (`ShellGeometry.margin`), the same margin from the strip (`ShellGeometry.stripCardGap`), and from the window's other edge as
  /// far as `pageFrame` is (9 at the top, 8 at the foot).
  static func stripPageRect(_ edge: SetupPreviewSpec.StripEdge) -> CGRect {
    let window = SetupPreviewSpec.stripWindowSize
    let stripRoom = ShellGeometry.stripHeight + ShellGeometry.stripCardGap
    let top = edge == .top ? stripRoom : pageFrame.minY
    let bottom = window.height - (edge == .bottom ? stripRoom : SetupPreviewSpec.windowSize.height - pageFrame.maxY)
    return CGRect(x: ShellGeometry.margin, y: top, width: window.width - 2 * ShellGeometry.margin, height: bottom - top)
  }
  /// All workspaces' box in the sidebar's foot with the workspace row (`ClutterBoxGlyph`, closed).
  private let footBox = ClutterBoxGlyph()
  /// The window's stoplights (`TrafficLightsView`): raspberry, mandarin and fig in the preview's appearance.
  private static func stoplights(dark: Bool) -> [NSColor] { [BrandColor.raspberry, .mandarin, .fig].map { $0.nsColor(dark: dark) } }
  /// The page card in the window.
  static let pageFrame = CGRect(x: 316, y: 9, width: 556, height: 843)

  // The stack, bottom to top, in `stage` (what blurs while macOS asks); the asking note over it.
  private let stage = PreviewFlipped()
  private let base = PreviewCanvas()
  private let veil = PreviewCanvas()
  private var toast: PreviewGlassPane?
  private let marks = PreviewCanvas()
  private var alert: DefaultBrowserAlert?
  /// Pick your icon's Dock along the window's foot (`Overlay.dock`).
  private var dock: PreviewDock?
  private var asking: MacOSAskingOverlay?
  /// The stage is the blurred copy (`PreviewBlur` on), and the old copy fading out over it in a swap.
  private var blurred = false
  private var blurScale: CGFloat = 0
  private var ghosts: [PreviewGhost] = []
  /// Probes over the favorite places while they wait for picks (`setup.slot.<n>`, E2E only), never hit.
  private let slotProbes = (0..<BrowserLibrary.defaultFavoriteLimit).map { _ in PreviewFlipped() }

  private let layers = PreviewLayers()
  private var targets: [(part: IntroPart, layer: CALayer)] = []
  private var applied: [ObjectIdentifier: IntroRevealState] = [:]
  private var observation: StateObservation?
  /// What the icons show (the favicon cache's, Dew's logo pick), read in `observation` and kept: `build` draws from it.
  private var icons = PreviewIcons()
  private var needsBuild = true
  private var builtInk: CGFloat = 0

  init(app: AppState, spec: SetupPreviewSpec) {
    self.app = app
    self.spec = spec
    super.init(frame: .zero)
    wantsLayer = true
    stage.wantsLayer = true
    stage.layerUsesCoreImageFilters = true
    addSubview(stage)
    for canvas in [base, veil, marks] { stage.addSubview(canvas) }
    addSubview(adProbe)
    addSubview(notePort)
    adProbe.isHidden = true
    notePort.isHidden = true
    ViewAnchors.tag(adProbe, "setup.adDemo.ad")
    ViewAnchors.tag(notePort, "setup.adDemo.note")
    for (index, probe) in slotProbes.enumerated() {
      probe.isHidden = true
      addSubview(probe)
      ViewAnchors.tag(probe, "setup.slot.\(index)")
    }
    if spec.page == .adDemo { enterAdDemo() }
  }

  /// A probe over `rect` (in the page card's area, window points), shown or not.
  private func placeProbe(_ probe: NSView, _ rect: CGRect?, area: CGRect) {
    guard let rect else { probe.isHidden = true; return }
    let page = pageRect
    let r = rect.offsetBy(dx: page.minX + area.minX, dy: page.minY + area.minY)
    probe.frame = CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale)
    probe.isHidden = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  // MARK: Browse in peace's ad (SetupAdDemoPage.swift's `PreviewAdPage`)

  /// What shows of the ad (`SetupAdDemo`: on the page, resting before the blocker that's on pops it, bursting, gone).
  private var adDemo = SetupAdDemo()
  /// "Ad blocked", for a moment where the ad was.
  private var adNoteShown = false
  /// The ad's layer as last drawn, for the burst's motion.
  private weak var adBanner: CALayer?
  /// Where the ad and the note are, for E2E (`setup.adDemo.ad`, `setup.adDemo.note`): views over their places, never hit.
  private let adProbe = PreviewFlipped()
  private let notePort = PreviewFlipped()

  /// The burst plays: animations on and Reduce Motion off (else the ad fades).
  private var adBursts: Bool { Motion.animationsAllowed && !Motion.reduceMotion }

  private func enterAdDemo() {
    adDemo = SetupAdDemo(played: PreviewAdPage.popped || spec.adBlockedAlready)
    adDemo.enter(blocked: spec.adBlocked)
    adNoteShown = false
    if adDemo.phase == .resting { adRest() }
  }

  /// The step shows its article, goes, or its switch moved.
  private func followAdDemo(from old: SetupPreviewSpec) {
    let was = old.page == .adDemo, now = spec.page == .adDemo
    if now, !was {
      enterAdDemo()
    } else if was, !now {
      adDemo.leave()
      adNoteShown = false
    } else if now, spec.adBlocked != old.adBlocked {
      adDemo.switched(on: spec.adBlocked)
      adNoteShown = false
      if adDemo.phase == .bursting { adBurst() }
    }
  }

  private func rebuildForAd(_ animation: Animation?) {
    if window != nil, bounds.width > 0 { build(animation) } else { needsBuild = true; needsLayout = true }
  }

  /// The first visit's rest, then the pop.
  private func adRest() {
    let generation = adDemo.generation
    Task { @MainActor [weak self] in
      // motion: a rest, not a move (the ad on the page for a moment before it pops)
      try? await Task.sleep(for: PreviewAdPage.restBeforePop)
      guard let self, self.adDemo.generation == generation else { return }
      self.adDemo.restEnded(generation)
      if self.adDemo.phase == .bursting { self.adBurst() }
    }
  }

  /// The pop: it blows up and bursts (its bits fly), then it's gone, the text closing up on a spring, and the note for a
  /// moment. With Reduce Motion or animations off it fades, no burst.
  private func adBurst() {
    PreviewAdPage.popped = true
    let generation = adDemo.generation
    let bursts = adBursts
    if bursts, let banner = adBanner { PreviewAdBurst.play(on: banner) }
    Task { @MainActor [weak self] in
      if bursts { try? await Task.sleep(for: .seconds(Motion.duration(PreviewAdPage.inflate + PreviewAdPage.pop))) }
      guard let self else { return }
      self.adDemo.burstEnded(generation)
      guard self.adDemo.phase == .blocked, self.adDemo.generation == generation else { return }
      self.rebuildForAd(bursts ? .spring(response: 0.35, dampingFraction: 0.7) : .easeOut(duration: 0.2))
      try? await Task.sleep(for: .seconds(Motion.duration(PreviewAdPage.settle)))
      guard self.adDemo.generation == generation else { return }
      self.adNoteShown = true
      self.rebuildForAd(.easeOut(duration: 0.2))
      // motion: a rest, not a move (how long the note stays)
      try? await Task.sleep(for: PreviewAdPage.noteStays)
      guard self.adDemo.generation == generation else { return }
      self.adNoteShown = false
      self.rebuildForAd(.easeOut(duration: 0.2))
    }
  }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      observe()
      needsBuild = true
      needsLayout = true
    } else {
      observation?.cancel()
      observation = nil
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsBuild = true
    needsLayout = true
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsBuild = true
    needsLayout = true
  }

  /// What the picture reads besides the spec: a site's favicon as the cache loads it, and Dew's logo pick (`DewLogoImage`),
  /// read here into `icons` (`layout` and `build` read only what's kept). Compared by value: the picture is
  /// built again only when an icon it shows changed, not on every write to the cache.
  private func observe() {
    observation?.cancel()
    observation = nil
    guard window != nil else { return }
    icons = PreviewIcons.read(spec.allIcons)
    observation = StateObservation(value: { [weak self] in self.map { PreviewIcons.read($0.spec.allIcons) } ?? PreviewIcons() },
                                  changed: { [weak self] animation in
      guard let self else { return }
      self.icons = PreviewIcons.read(self.spec.allIcons)
      self.build(animation)
    })
  }

  /// Pixels per window point: the screen's scale times the picture's, a little over (so it's never soft).
  private var inkScale: CGFloat {
    max(1, ((window?.backingScaleFactor ?? 2) * scale * 4).rounded(.up) / 4)
  }

  /// Favorite place `index`'s frame in this view's points: two rows of three (`FavoriteGrid`), as `favorites` draws them.
  func favoritePlaceFrame(_ index: Int) -> CGRect {
    let r = favoritePlace(index)
    return CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale)
  }

  /// Favorite place `index` in window points.
  private func favoritePlace(_ index: Int) -> CGRect {
    let width = FavoriteGrid.tileWidth(columns: 3, width: columnWidth)
    let spacing = FavoriteGrid.columnSpacing(columns: 3)
    let height = FavoriteGrid.tileHeight
    let row = index / 3, column = index % 3
    return CGRect(x: 60 + dx + sx + CGFloat(column) * (width + spacing), y: 45.5 + dy + CGFloat(row) * (height + FavoriteGrid.rowSpacing),
                  width: width, height: height)
  }

  private func placeSlotProbes() {
    let shows = spec.dashedEmpty && spec.strip == nil
    for (index, probe) in slotProbes.enumerated() {
      probe.isHidden = !shows
      if shows { probe.frame = favoritePlaceFrame(index) }
    }
  }

  override func layout() {
    super.layout()
    stage.frame = bounds
    placeSlotProbes()
    for copy in ghosts { copy.frame = bounds }
    asking?.frame = bounds
    for canvas in [base, veil, marks] {
      canvas.frame = bounds
      canvas.scale = scale
    }
    if needsBuild || builtInk != inkScale {
      build(nil)
    } else {
      placePanes(nil)
      placeAsking(nil)
    }
  }

  // MARK: Building

  private func build(_ animation: Animation?) {
    needsBuild = false
    builtInk = inkScale
    // While macOS asks the window is blurred (`PreviewBlur`), and turning the blur on or off swaps the whole window for
    // a new copy: under the change's animation the old copy, as it was, fades out while the new one, drawn whole in the
    // new spec, fades in (`.opacity` both ways, the same curve). The swap's animation is the transaction's: none when
    // macOS's prompt comes up or is answered on the page (it snaps), the page's `.easeInOut(duration: 0.3)` when Not
    // now or the answer moves the setup on.
    let blurs = spec.overlay == .macOSAsking
    let swaps = blurs != blurred
    let fades = swaps && AnimationPolicy.app(animation) != nil && window != nil && stage.bounds.width > 0
    let oldCopy = fades ? stageCopy() : nil
    let inner = fades ? nil : animation
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let t = PreviewTheme(dark: dark)
    let d = PreviewDraw(layers: layers, appearance: appearance, dark: dark, ink: inkScale)
    // The icons it draws are the kept ones, for the parts drawn here and the panes that draw themselves (Lazy Search's).
    let outerIcons = PreviewFavicon.building
    PreviewFavicon.building = icons
    defer { PreviewFavicon.building = outerIcons }
    layers.begin(inner)
    targets = []
    titleBar(d, t)
    if spec.strip != nil {
      // The strip in the column's place: none of the column's parts (workspaces, foot, favorites' grid, title, rows, rings).
      strip(d, t)
    } else {
      if row { sidebarFoot(d, t) } else { workspaces(d, t) }
      favorites(d, t)
      title(d, t)
      pages(d, t)
    }
    page(d, t)
    // With the strip at the bottom the stoplights stay top left, over the page's bar: drawn after it, so they're on it.
    if spec.strip == .bottom { stoplights(d, t, key: "lights.overPage", y: barCenter) }
    pageVeil(d, t)
    if spec.strip == nil { highlights(d, t) }
    layers.end()
    placeSlotProbes()
    placePanes(inner)
    placeAsking(animation)
    if swaps {
      swapBlur(blurs, oldCopy: oldCopy, animation: fades ? animation : nil)
    } else if blurred, blurScale != scale {
      // The picture drawn at another scale: the blur's radius with it.
      blurScale = scale
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      stage.layer?.filters = PreviewInk.blur(6 * scale).map { [$0] }
      CATransaction.commit()
    }
    applied = [:]
    applyReveal()
  }

  /// The window as it is now, sharp, for the old copy of a swap: the stage's layers drawn into a bitmap at the screen's
  /// scale (`render(in:)` draws contents, sublayers, transforms and shadows, and leaves filters out, so the blur isn't in
  /// it). The panes' glass draws as its fill.
  private func stageCopy() -> CGImage? {
    guard let layer = stage.layer else { return nil }
    let size = stage.bounds.size
    let pixels = window?.backingScaleFactor ?? 2
    let width = Int((size.width * pixels).rounded()), height = Int((size.height * pixels).rounded())
    guard width > 0, height > 0,
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    context.scaleBy(x: pixels, y: pixels)
    // The stage is flipped: it draws top-down.
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    layer.render(in: context)
    return context.makeImage()
  }

  /// The stage takes the blur (6 pt in the window's points: the blur is inside the scaling) or loses it at once: it's
  /// the new copy, shown whole at once without an animation. With one it fades in from 0 while `oldCopy`, over it,
  /// fades out (blurred too if the old copy was) from where it shows, then goes. A swap during another's fade leaves
  /// that fade's old copy fading out to its end.
  private func swapBlur(_ on: Bool, oldCopy: CGImage?, animation: Animation?) {
    blurred = on
    blurScale = scale
    guard let layer = stage.layer else { return }
    let shownOpacity = layer.presentation()?.opacity ?? layer.opacity
    LayerMotion.stop(layer, "opacity")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.filters = on ? PreviewInk.blur(6 * scale).map { [$0] } : nil
    layer.opacity = 1
    CATransaction.commit()
    guard let animation, let oldCopy else { return }
    let copy = PreviewGhost(image: oldCopy)
    copy.frame = stage.frame
    copy.layer?.filters = on ? nil : PreviewInk.blur(6 * scale).map { [$0] }
    // Over the stage and any older copy still fading.
    addSubview(copy, positioned: .above, relativeTo: ghosts.last ?? stage)
    ghosts.append(copy)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = 0
    copy.layer?.opacity = shownOpacity
    CATransaction.commit()
    LayerMotion.set(layer, "opacity", to: 1, animation: animation)
    if let copyLayer = copy.layer { LayerMotion.set(copyLayer, "opacity", to: 0, animation: animation) }
    DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak self, weak copy] in
      guard let copy else { return }
      copy.removeFromSuperview()
      self?.ghosts.removeAll { $0 === copy }
    }
  }

  private func accent(_ t: PreviewTheme) -> NSColor {
    ((t.dark ? spec.accentDark : nil) ?? spec.accent)?.nsColor ?? t.selected
  }

  /// Design exception P4 (X16): the picture shares the regular toolbar's controls at the app's point sizes.
  private func titleBar(_ d: PreviewDraw, _ t: PreviewTheme) {
    if let edge = spec.strip {
      if edge == .top { stoplights(d, t, key: "lights", y: ShellGeometry.stripHeight / 2) }
      return
    }
    stoplights(d, t, key: "lights", y: barCenter, trailing: right)
    let lights = lightsRect(y: barCenter, trailing: right)
    let plate = Metrics.topBarButtonMaxWidth
    let start = right ? pageRect.maxX + Metrics.appMargin : lights.maxX + TopBar.lightsGap
    let end = right ? lights.minX - 12 : pageRect.minX - Metrics.appMargin
    let keyWidth = Self.askWidth
    let tools = d.group("toolbar", in: base.content, frame: CGRect(x: start, y: barCenter - Metrics.topBarRowHeight / 2,
                                                                    width: end - start, height: Metrics.topBarRowHeight))
    targets.append((part: .previewToolbar, layer: tools))
    let y = Metrics.topBarRowHeight / 2
    d.ink("tool.toggle", d.symbol(right ? "panel.right.open" : "panel.left.open", size: Metrics.topBarSymbolSize, color: t.icon),
          in: tools, center: CGPoint(x: plate / 2, y: y))
    let keyX = end - start - keyWidth
    if right {
      pageActions(in: tools, endingAt: keyX - TopBar.leftRowGap, y: y, d, t)
    }
    askButton("tool.ask", in: tools, x: keyX, y: y, d, t)
  }

  private static var askWidth: CGFloat {
    TopBarButton.keyWidth((DewAgentButton.ask, DewAgentButton.close), font: .systemFont(ofSize: 13, weight: .medium))
  }

  private func askButton(_ key: String, in parent: CALayer, x: CGFloat, y: CGFloat, _ d: PreviewDraw, _ t: PreviewTheme) {
    let frame = CGRect(x: x, y: y - Metrics.dewAgentKeyHeight / 2, width: Self.askWidth, height: Metrics.dewAgentKeyHeight)
    PreviewFavoriteEmboss.draw(key, in: parent, frame: frame, fill: PreviewFavoriteEmboss.fill(dark: t.dark),
                               cornerRadius: Metrics.dewAgentKeyCornerRadius, d: d)
    d.ink(key + ".words", d.text(DewAgentButton.ask, size: 13, weight: .medium, color: t.text),
          in: parent, center: CGPoint(x: frame.midX, y: frame.midY))
  }

  private func pageActions(in parent: CALayer, endingAt end: CGFloat, y: CGFloat, _ d: PreviewDraw, _ t: PreviewTheme) {
    let plate = Metrics.topBarButtonMaxWidth
    let x = end - plate / 2
    d.ink("tool.focus", d.symbol("circle.circle", size: Metrics.topBarSymbolSize, color: t.icon),
          in: parent, center: CGPoint(x: x - plate - Metrics.topBarPlateGap, y: y))
    d.ink("tool.side", d.symbol(BarButtons.panelSymbol(false), size: Metrics.topBarSymbolSize, color: t.icon),
          in: parent, center: CGPoint(x: x, y: y))
  }

  private func lightsRect(y: CGFloat, trailing: Bool) -> CGRect {
    var rect = Self.lightsFrame(y: y)
    if trailing { rect.origin.x = spec.shownWindowSize.width - rect.maxX }
    return rect
  }

  /// The stoplights' frame, centered on `y`.
  private static func lightsFrame(y: CGFloat) -> CGRect {
    let size = Metrics.stoplightSize, gap = Metrics.stoplightSpacing
    return CGRect(x: TopBar.stoplightsInset, y: y - size / 2, width: 3 * size + 2 * gap, height: size)
  }

  private func stoplights(_ d: PreviewDraw, _ t: PreviewTheme, key: String, y: CGFloat, trailing: Bool = false) {
    let size = Metrics.stoplightSize, gap = Metrics.stoplightSpacing
    let lights = d.group(key, in: base.content, frame: lightsRect(y: y, trailing: trailing))
    targets.append((part: .previewStoplights, layer: lights))
    for (i, color) in Self.stoplights(dark: t.dark).enumerated() {
      let rect = CGRect(x: CGFloat(i) * (size + gap), y: 0, width: size, height: size)
      d.shape("\(key).\(i)", in: lights, frame: rect, path: CGPath(ellipseIn: CGRect(origin: .zero, size: rect.size), transform: nil), fill: color)
    }
  }

  /// The sidebar as a strip across the window's top or bottom (`SetupPreviewSpec.strip`), in `StripRow`'s order and sizes,
  /// 44 pt tall with its parts on its middle: the stoplights (at the top only), the workspace's chip (its icon, name and ▾
  /// on a flat fill, r10), the favorites' icons in their carved-in well (30 × 22 places, 4 pt in, 6 apart), the pinned
  /// pages as icons and their rule, the even pills (`SidebarStripItems.pillWidths`: the shown one raised in the accent as
  /// the column's selected row, the others a hairline; a folder's and a page with subpages' "⌄ n"), + after the last, then
  /// Ask Dew's raised key, the title row's focus mode and side page, and ☰ at its end. Drawn with the column's parts.
  private func strip(_ d: PreviewDraw, _ t: PreviewTheme) {
    guard let edge = spec.strip else { return }
    let window = spec.shownWindowSize
    let height = ShellGeometry.stripHeight
    let g = d.group("strip", in: base.content, frame: CGRect(x: 0, y: edge == .top ? 0 : window.height - height, width: window.width, height: height))
    func centered(_ h: CGFloat) -> CGFloat { ((height - h) / 2).rounded() }
    let spacing: CGFloat = 6
    let radius = Metrics.tabRowCornerRadius
    // After the stoplights (at the top), else on the cards' edge.
    var x = edge == .top ? Self.lightsFrame(y: 0).maxX + 4 + spacing : ShellGeometry.margin

    // The workspace's chip: its icon in a 22 pt box, its name (13 semibold), ▾, 6 apart.
    let name = d.text(spec.title, size: 13, weight: .semibold, color: t.text)
    let chevron = d.symbol("chevron.down", size: 9, weight: .bold, color: t.icon)
    let chipWidth = StripWorkspaceChip.tileInset + 22 + 6 + (name?.size.width ?? 0) + 6 + (chevron?.size.width ?? 0) + StripWorkspaceChip.chevronInset
    let chipFrame = CGRect(x: x, y: centered(30), width: chipWidth, height: 30)
    let chip = d.group("strip.chip", in: g, frame: chipFrame)
    let chipLocal = CGRect(origin: .zero, size: chipFrame.size)
    d.shape("strip.chip.fill", in: chip, frame: chipLocal, path: Shapes.continuous(chipLocal, radius: radius), fill: PreviewFavoriteEmboss.fill(dark: t.dark))
    if let icon = spec.titleIcon.flatMap({ PreviewWorkspaceIcon.drawn($0, size: 18, color: .labelColor, d: d) }) {
      d.ink("strip.chip.icon", icon, in: chip, center: CGPoint(x: StripWorkspaceChip.tileInset + 11, y: 15))
    }
    d.ink("strip.chip.name", name, in: chip, origin: CGPoint(x: StripWorkspaceChip.tileInset + 28, y: 15 - (name?.size.height ?? 0) / 2))
    if let chevron {
      d.ink("strip.chip.chevron", chevron, in: chip, origin: CGPoint(x: chipWidth - StripWorkspaceChip.chevronInset - chevron.size.width,
                                                                     y: 15 - chevron.size.height / 2))
    }
    let favorites = spec.favorites.compactMap { $0 }
    x = chipFrame.maxX + (favorites.isEmpty ? 8 : 12)

    // The favorites' icons (16 pt) in their well, as tall as the pills and on their band.
    if !favorites.isEmpty {
      let pad: CGFloat = 4, gap: CGFloat = 6, place = StripFavoriteTile.wellSize
      let count = CGFloat(favorites.count)
      let well = CGRect(x: x, y: centered(place.height + 2 * pad), width: 2 * pad + count * place.width + (count - 1) * gap,
                        height: place.height + 2 * pad)
      PreviewCarvedCard.draw("strip.well", in: g, frame: well, fill: t.folderCard, cornerRadius: radius, d: d)
      for (i, icon) in favorites.enumerated() {
        let placeX = well.minX + pad + CGFloat(i) * (place.width + gap)
        PreviewFavicon.draw("strip.favorite.\(i)", icon, size: 16, in: g,
                            origin: CGPoint(x: placeX + (place.width - 16) / 2, y: well.minY + pad + (place.height - 16) / 2), d: d)
      }
      x = well.maxX + 12
    }

    let button = Metrics.topBarButtonMaxWidth + Metrics.topBarPlateGap
    var end = window.width - ShellGeometry.margin - button
    d.ink("strip.allPages", d.symbol("list.bullet", size: Metrics.topBarSymbolSize, color: t.icon),
          in: g, center: CGPoint(x: end + button / 2, y: height / 2))
    end -= spacing
    pageActions(in: g, endingAt: end, y: height / 2, d, t)
    end -= 2 * button + spacing + Self.askWidth
    askButton("strip.dewAgent", in: g, x: end, y: height / 2, d, t)

    // The pills take what's between, leaving + its room.
    let (pinned, pills) = stripPills()
    let pillsX = x
    let pillsEnd = max(x, end - 2 * spacing - button)
    let pinnedWidth = CGFloat(pinned.count) * 40 + (pinned.isEmpty ? 0 : 12)
    let shown = pills.firstIndex(where: \.shown)
    let widths = SidebarStripItems.pillWidths(count: max(1, pills.count), selected: shown == nil ? nil : 0, room: pillsEnd - pillsX - pinnedWidth)
    let even = widths.count > 1 ? widths[1] : widths.first ?? 112
    let shownWidth = max(widths.first ?? even, even)
    var first = true
    func advance(_ width: CGFloat) -> CGFloat {
      if !first { x += 4 }
      first = false
      defer { x += width }
      return x
    }
    for (i, icon) in pinned.enumerated() {
      let at = advance(36)
      PreviewFavicon.draw("strip.pinned.\(i)", icon, in: g, origin: CGPoint(x: at + (36 - Metrics.faviconSize) / 2, y: centered(Metrics.faviconSize)), d: d)
    }
    if !pinned.isEmpty {
      // The Pinned section's line: a 1 × 18 rule (primary 12 %) in its 9 pt place.
      let at = advance(9)
      let rule = d.group("strip.pinnedRule", in: g, frame: CGRect(x: at + 4, y: centered(18), width: 1, height: 18))
      d.layers.color(rule, "backgroundColor", d.cg(t.text.withAlphaComponent(t.text.alphaComponent * 0.12)))
    }
    for (i, pill) in pills.enumerated() {
      let w = pill.shown ? shownWidth : even
      // Past the room the row scrolls in the app: the picture shows what fits.
      guard x + (first ? 0 : 4) + w <= pillsEnd else { break }
      let frame = CGRect(x: advance(w), y: centered(30), width: w, height: 30)
      stripPill("strip.pill.\(i)", pill, frame: frame, in: g, d, t)
    }
    let used = x - pillsX
    d.ink("strip.newPage", d.symbol("plus", size: Metrics.topBarSymbolSize, color: t.icon),
          in: g, center: CGPoint(x: pillsX + used + (used > 0 ? 2 : 0) + button / 2, y: height / 2))
  }

  /// A pill of the strip (`StripPill`), its parts as the column's.
  private struct StripPillShown {
    var icon: SetupPreviewSpec.Icon?
    var folderIcon: String?
    var title: String
    /// A folder's pages, or a page's subpages: "⌄ n".
    var count = 0
    /// The page shown (in it).
    var shown = false
  }

  /// The strip's entries from `spec.items` (`SidebarStripItems`): the pinned pages as icons; a pill per page with its
  /// subpages and per folder; New Page is the strip's +.
  private func stripPills() -> (pinned: [SetupPreviewSpec.Icon], pills: [StripPillShown]) {
    var pinned: [SetupPreviewSpec.Icon] = []
    var pills: [StripPillShown] = []
    func isSelected(_ item: SetupPreviewSpec.Item) -> Bool {
      if case .page(_, _, _, true, _) = item { return true } else { return false }
    }
    for item in spec.items {
      switch item {
      case let .page(icon, title, isPinned, selected, child):
        if child, !pills.isEmpty {
          pills[pills.count - 1].count += 1
          if selected { pills[pills.count - 1].shown = true }
        } else if isPinned {
          pinned.append(icon)
        } else {
          pills.append(StripPillShown(icon: icon, title: title, shown: selected))
        }
      case let .folder(icon, name, pages):
        pills.append(StripPillShown(folderIcon: icon ?? "folder", title: name, count: pages.count, shown: pages.contains(where: isSelected)))
      case .newPage:
        continue
      }
    }
    return (pinned, pills)
  }

  /// One pill: the shown one raised in the accent (the column's selected row), the others a 1 pt hairline (primary 6 %);
  /// its icon 9 pt in (a page's favicon, 15 pt, or a folder's in a 16 pt box), its title (13), "⌄ n" on a capsule at its
  /// end (11 medium, primary 7 %, 18 tall); under 60 pt, its icon alone, centered.
  private func stripPill(_ key: String, _ pill: StripPillShown, frame: CGRect, in parent: CALayer, _ d: PreviewDraw, _ t: PreviewTheme) {
    let g = d.group(key, in: parent, frame: frame)
    let local = CGRect(origin: .zero, size: frame.size)
    let radius = Metrics.tabRowCornerRadius
    if pill.shown {
      PreviewEmbossed.draw("\(key).lit", in: g, frame: local, fill: accent(t), d: d)
    } else {
      d.shape("\(key).edge", in: g, frame: local, path: Shapes.continuous(local.insetBy(dx: 0.5, dy: 0.5), radius: radius - 0.5), fill: nil,
              stroke: t.text.withAlphaComponent(t.text.alphaComponent * 0.06), lineWidth: 1)
    }
    let iconOnly = frame.width < 60
    let box: CGFloat = pill.folderIcon == nil ? Metrics.faviconSize : 16
    let iconX = iconOnly ? ((frame.width - box) / 2).rounded() : 9
    let iconRect = CGRect(x: iconX, y: ((frame.height - box) / 2).rounded(), width: box, height: box)
    if let icon = pill.icon {
      PreviewFavicon.draw("\(key).icon", icon, in: g, origin: iconRect.origin, d: d)
    } else if let folder = pill.folderIcon {
      d.ink("\(key).icon", PreviewWorkspaceIcon.drawn(folder, size: 13, color: t.icon, d: d), in: g, center: CGPoint(x: iconRect.midX, y: iconRect.midY))
    }
    guard !iconOnly else { return }
    var trailing = frame.width - 9
    if pill.count > 0, let number = d.text("\(pill.count)", size: 11, weight: .medium, color: t.text) {
      let chevron = d.symbol("chevron.down", size: 8, weight: .bold, color: t.text)
      let width = 5 + (chevron?.size.width ?? 0) + 2 + number.size.width + 5
      let capsule = CGRect(x: trailing - width, y: ((frame.height - 18) / 2).rounded(), width: width, height: 18)
      d.shape("\(key).count", in: g, frame: capsule, path: Shapes.continuous(CGRect(origin: .zero, size: capsule.size), radius: Metrics.tabActionCornerRadius),
              fill: t.text.withAlphaComponent(t.text.alphaComponent * 0.07))
      if let chevron {
        d.ink("\(key).count.chevron", chevron, in: g, origin: CGPoint(x: capsule.minX + 5, y: capsule.midY - chevron.size.height / 2))
      }
      d.ink("\(key).count.number", number, in: g, origin: CGPoint(x: capsule.maxX - 5 - number.size.width, y: capsule.midY - number.size.height / 2))
      trailing = capsule.minX - 2
    }
    trailing -= 6
    let titleX = iconRect.maxX + 6
    if let title = d.text(pill.title, size: 13, color: t.text, maxWidth: max(0, trailing - titleX)) {
      d.ink("\(key).title", title, in: g, origin: CGPoint(x: titleX, y: (frame.height - title.size.height) / 2))
    }
  }

  /// The workspaces' column: 38 pt tiles, 44 apart, the current one lit, then "+".
  private func workspaces(_ d: PreviewDraw, _ t: PreviewTheme) {
    let root = base.content
    let tile = Metrics.workspaceTileSize, pitch = Metrics.workspaceTilePitch
    let middle = CGPoint(x: tile / 2, y: tile / 2)
    for (i, icon) in spec.workspaces.enumerated() {
      let g = d.group("ws.\(i)", in: root, frame: CGRect(x: wsX, y: 47 + bandOffset + CGFloat(i) * pitch, width: tile, height: tile))
      targets.append((part: .workspace(i), layer: g))
      if i == 0 {
        let lit = accent(t)
        d.shape("ws.0.lit", in: g, frame: CGRect(x: 0, y: 0, width: tile, height: tile),
                path: Shapes.continuous(CGRect(x: 0, y: 0, width: tile, height: tile), radius: 10),
                fill: lit.withAlphaComponent(lit.alphaComponent * 0.9))
      }
      d.ink("ws.\(i).icon", PreviewWorkspaceIcon.drawn(icon, size: 21, color: t.icon, d: d), in: g, center: middle)
    }
    // The rail's "+" makes room for the workspaces' badge when they're marked.
    let plus = d.group("ws.plus", in: root, frame: CGRect(x: wsX, y: 47 + bandOffset + CGFloat(spec.workspaces.count) * pitch, width: tile, height: tile))
    targets.append((part: .workspacePlus, layer: plus))
    d.ink("ws.plus.glyph", d.symbol("plus", size: 15, weight: .medium, color: t.muted), in: plus, center: middle,
          opacity: spec.badges && spec.highlights.contains(where: \.isWorkspaces) ? 0 : 1)
  }

  /// The workspace row's foot of the sidebar (`sidebarFoot`, as `SidebarView`'s): All workspaces' box (closed, 25 pt, the
  /// muted ink at 50 %) in the bottom-left corner, "+" (15 pt medium, muted) in the bottom-right one, each centered in its
  /// corner cell (`SidebarCornerButton.cell`), 8 pt above the window's foot, across the page column.
  private func sidebarFoot(_ d: PreviewDraw, _ t: PreviewTheme) {
    let cell = SidebarCornerButton.cell
    let frame = CGRect(x: 60 + dx + sx, y: SetupPreviewSpec.windowSize.height - 8 - cell, width: columnWidth, height: cell)
    let g = d.group("foot", in: base.content, frame: frame)
    let box = d.group("foot.box", in: g, frame: CGRect(x: 0, y: 0, width: cell, height: cell), opacity: 0.5)
    if footBox.layer.superlayer !== box { box.addSublayer(footBox.layer) }
    let size = 20 * SidebarCornerButton.scale
    footBox.place(CGRect(x: (cell - size) / 2, y: (cell - size) / 2, width: size, height: size), color: t.muted, appearance: d.appearance)
    d.ink("foot.plus", d.symbol("plus", size: 15, weight: .medium, color: t.muted), in: g, center: CGPoint(x: frame.width - cell / 2, y: cell / 2))
  }

  /// The favorites: two rows of three tiles (`FavoriteGrid`); an empty place is a carved well, or a "+" waiting for a pick.
  /// Where a tile dragged over them would land (`spec.dropSlot`), the lit drop outline 3 pt out (`DropOutline`: 2 pt dashed
  /// `[4, 6]`, round caps, a 12 % fill) in the setup's accent, the one a picked tile's ring has, moving from place to place
  /// with the drag; the place itself is left clear for the dragged copy, which fills it (`SetupPickCopy`), and its pinned
  /// page comes in as the copy fades on the drop. Under Reduce Motion the copy only fades, and the place shows its pinned
  /// page at once.
  private func favorites(_ d: PreviewDraw, _ t: PreviewTheme) {
    let root = base.content
    let radius = Metrics.tabRowCornerRadius
    for index in 0..<6 {
      let frame = favoritePlace(index)
      let width = frame.width, height = frame.height
      let key = "applet.\(index)"
      let g = d.group(key, in: root, frame: frame)
      targets.append((part: .favorite(index), layer: g))
      let local = CGRect(origin: .zero, size: frame.size)
      let icon = spec.favorites.indices.contains(index) ? spec.favorites[index] : nil
      if let icon {
        // The app's own tile: the light chip over the sidebar's glass (white 6 % dark, 42 % light),
        // in the favorites' emboss (`Emboss`'s pictures).
        let chip = d.group("\(key).chip", in: g, frame: local, opacity: spec.dropSlot == index && !Motion.reduceMotion ? 0 : 1)
        PreviewFavoriteEmboss.draw("\(key).tile", in: chip, frame: local, fill: PreviewFavoriteEmboss.fill(dark: t.dark), d: d)
        PreviewFavicon.draw("\(key).icon", icon, size: 18, in: chip, origin: CGPoint(x: (width - 18) / 2, y: (height - 18) / 2), d: d)
      } else {
        PreviewCarvedCard.draw("\(key).well", in: g, frame: local, fill: t.folderCard, cornerRadius: radius, d: d)
        if spec.dashedEmpty {
          // A free spot: its well with a "+".
          d.ink("\(key).plus", d.symbol("plus", size: 15, weight: .medium, color: t.muted), in: g, center: CGPoint(x: local.midX, y: local.midY))
        }
      }
    }
    if let slot = spec.dropSlot, (0..<6).contains(slot) {
      let frame = favoritePlace(slot).insetBy(dx: -3, dy: -3)
      let local = CGRect(origin: .zero, size: frame.size)
      let accent = SetupColors.accent
      // Keyed by place under Reduce Motion: it fades from place to place instead of moving (design rule M7).
      let key = Motion.reduceMotion ? "applet.drop.\(slot)" : "applet.drop"
      let outline = d.shape(key, in: root, frame: frame, path: Shapes.continuous(local.insetBy(dx: 1, dy: 1), radius: radius + 2),
                            fill: accent.opacity(0.12), stroke: accent, lineWidth: 2)
      outline.lineCap = .round
      outline.lineDashPattern = [4, 6]
    }
  }

  /// The workspace's title and its icon, 6 pt apart, in a 229 × 35 box; with the workspace row, the row's title
  /// (`WorkspaceRowTitle`): the workspace's icon (18 pt) in a page's favicon column, 8 pt, then its name (15 pt
  /// semibold), 5 pt in, in a pill's height across the column.
  private func title(_ d: PreviewDraw, _ t: PreviewTheme) {
    if row {
      let frame = CGRect(x: 60 + dx + sx, y: 151 + dy, width: columnWidth, height: Metrics.tabPillHeight)  // text-size: intro
      let g = d.group("title", in: base.content, frame: frame)
      targets.append((part: .previewTitle, layer: g))
      var x = Metrics.tabPadding
      if let icon = spec.titleIcon.flatMap({ PreviewWorkspaceIcon.drawn($0, size: 18, color: .labelColor, d: d) }) {
        // text-size: intro (plays at Default)
        d.ink("title.icon", icon, in: g, origin: CGPoint(x: x + (Metrics.leftIconWidth - icon.size.width) / 2, y: (frame.height - icon.size.height) / 2))
        x += Metrics.leftIconWidth + 8  // text-size: intro
      }
      if let text = d.text(spec.title, size: 15, weight: .semibold, color: t.text, maxWidth: max(0, frame.width - x)) {
        d.ink("title.text", text, in: g, origin: CGPoint(x: x, y: (frame.height - text.size.height) / 2))
      }
      return
    }
    let frame = CGRect(x: 69 + sx, y: 151.5 + bandOffset, width: Self.columnWidth - 18, height: Metrics.workspaceTitleHeight)  // text-size: intro
    let g = d.group("title", in: base.content, frame: frame)
    targets.append((part: .previewTitle, layer: g))
    let icon = spec.titleIcon.flatMap { PreviewWorkspaceIcon.drawn($0, size: 15, color: .labelColor, d: d) }
    let room = frame.width - (icon.map { $0.size.width + 6 } ?? 0)
    let text = d.text(spec.title, size: 15, weight: .medium, color: t.text, maxWidth: room)
    var x: CGFloat = 0
    if let text {
      d.ink("title.text", text, in: g, origin: CGPoint(x: 0, y: (frame.height - text.size.height) / 2))
      x = text.size.width + 6
    }
    if let icon { d.ink("title.icon", icon, in: g, origin: CGPoint(x: x, y: (frame.height - icon.size.height) / 2)) }
  }

  /// The pages, 40 pt rows from 198.5 down: pages, folders (their row, then their pages on a carved card, in line with
  /// its icon) and New Page; with the workspace row, the Pinned section's line right before New Page (`pinLine`), and no
  /// pin on the rows above it (the place says they're pinned: `TabRow.showsPin`).
  private func pages(_ d: PreviewDraw, _ t: PreviewTheme) {
    let root = base.content
    let width = columnWidth
    let pitch = Metrics.tabRowPitch  // text-size: intro
    let fill = accent(t)
    let x0 = 60 + dx + sx
    var y: CGFloat = 198.5 + dy
    for (index, item) in spec.items.enumerated() {
      let key = "row.\(index)"
      let showsPin = spec.pinLineIndex.map { index > $0 } ?? true
      switch item {
      case let .page(icon, title, pinned, selected, child):
        let g = d.group(key, in: root, frame: CGRect(x: x0, y: y, width: width, height: pitch))
        targets.append((part: .row(index, folder: false), layer: g))
        PreviewPageRow.draw("\(key).page", in: g, frame: CGRect(x: 0, y: 0, width: width, height: pitch), theme: t, favicon: icon,
                                title: title, pinned: pinned && showsPin, selected: selected, child: child, selectedFill: fill, d: d)
        y += pitch
      case let .folder(icon, name, pages):
        let card = pages.isEmpty ? 0 : CGFloat(pages.count) * pitch + 4
        let g = d.group(key, in: root, frame: CGRect(x: x0, y: y, width: width, height: pitch + card))
        targets.append((part: .row(index, folder: true), layer: g))
        let k = "\(key).folder"
        let middle = pitch / 2
        if let arrow = d.symbol("arrowtriangle.down.fill", size: 9, color: t.muted) {
          d.ink("\(k).arrow", arrow, in: g, origin: CGPoint(x: 13, y: middle - arrow.size.height / 2))
        }
        let glyph = icon.map { PreviewWorkspaceIcon.drawn($0, size: 15, color: t.icon, d: d) } ?? d.symbol("folder", size: 13, color: t.icon)
        if let glyph { d.ink("\(k).icon", glyph, in: g, origin: CGPoint(x: 38, y: middle - glyph.size.height / 2)) }
        if let label = d.text(name, size: 15, weight: .semibold, color: t.text, maxWidth: width) {
          d.ink("\(k).name", label, in: g, origin: CGPoint(x: 65, y: middle - label.size.height / 2))
        }
        if !pages.isEmpty {
          // The same 4 pt around each pill on every side (the rows' own 2 pt above and below, plus 2), so the card's edges
          // sit as far from the pills as the pills sit from each other; corners concentric with the pills'.
          let cardFrame = CGRect(x: 27.5 - 4, y: pitch, width: width - (27.5 - 4), height: card)
          PreviewCarvedCard.draw("\(k).card", in: g, frame: cardFrame, fill: t.folderCard, cornerRadius: Metrics.tabRowCornerRadius + 4, d: d)
          for (j, page) in pages.enumerated() {
            guard case let .page(icon, title, pinned, selected, child) = page else { continue }
            PreviewPageRow.draw("\(k).page.\(j)", in: g,
                                    frame: CGRect(x: cardFrame.minX + 4, y: pitch + 2 + CGFloat(j) * pitch, width: cardFrame.width - 8, height: pitch),
                                    theme: t, favicon: icon, title: title, pinned: pinned && showsPin, selected: selected, iconX: 20,
                                    child: child, selectedFill: fill, d: d)
          }
        }
        y += pitch + card
      case .newPage:
        if spec.pinLineIndex == index {
          let line = d.group("\(key).lockLine", in: root, frame: CGRect(x: x0, y: y, width: width, height: spec.pinLineRoom))
          targets.append((part: .row(index, folder: false), layer: line))
          pinLine(line, width: width, d, t)
          y += spec.pinLineRoom
        }
        let g = d.group(key, in: root, frame: CGRect(x: x0, y: y, width: width, height: pitch))
        targets.append((part: .row(index, folder: false), layer: g))
        d.ink("\(key).new.plus", d.symbol("plus", size: 15, color: t.muted), in: g, center: CGPoint(x: 10 + 7.5, y: pitch / 2))
        if let label = d.text("New Page", size: 15, color: t.muted, maxWidth: width - 35) {
          d.ink("\(key).new.text", label, in: g, origin: CGPoint(x: 35, y: (pitch - label.size.height) / 2))
        }
        y += pitch
      }
    }
  }

  /// The Pinned section's line (`pinLine`, as `WorkspaceActionsRow`): the pin it starts with while pages are above it
  /// (11 pt medium, the text at 65 %, in a favicon's width 7 pt in), the hairline (the text at 14 %, 0.5 pt), Tidy's broom
  /// (15 pt in a 26 pt box) and Clear (12 pt medium, 7 pt either side) at its end, 4 apart, in a 22 pt row with 6 pt above
  /// and below (at rest with nothing pinned yet, zero gap above the hairline — "Drop here to pin" reveals on hover).
  private func pinLine(_ g: CALayer, width: CGFloat, _ d: PreviewDraw, _ t: PreviewTheme) {
    let room = SetupPreviewSpec.pinLineRoomAround
    let lineH = SetupPreviewSpec.pinLineHeight
    let mid = room + lineH / 2
    let ink = t.text.withAlphaComponent(t.text.alphaComponent * 0.65)
    var x = Metrics.tabContentInset - 7
    if spec.pinsAboveLine {
      x += 7
      // Design exception P4 (X12): the intro's picture pins pinned rows as the app does.
      if let pin = d.symbol("dew.pin.fill", size: 11, weight: .medium, color: ink) {
        d.ink("line.lock", pin, in: g, center: CGPoint(x: x + Metrics.faviconSize / 2, y: mid))  // text-size: intro
      }
      x += Metrics.faviconSize  // text-size: intro
    }
    let lineStart = x + (spec.pinsAboveLine ? 6 : 7)
    // The end: Clear (7 pt either side of its words), 4 pt after the broom's 26 pt box, `tabContentInset - 10` from the edge.
    let right = width - (Metrics.tabContentInset - 10)
    var end = right
    if let clear = d.text("Clear", size: 12, weight: .medium, color: ink) {
      end -= clear.size.width + 14
      d.ink("line.clear", clear, in: g, origin: CGPoint(x: end + 7, y: mid - clear.size.height / 2))
    }
    end -= 4 + 26
    if let image = DewImage.nsImage(named: DewSymbol.tidyBroom.rawValue),
       let broom = WorkspaceRowTile.tint(image, ink, pointSize: 15, appearance: d.appearance, scale: d.ink, fixed: true) {
      let layer = d.group("line.broom", in: g, frame: CGRect(x: end + 13 - broom.size.width / 2, y: mid - 7.5, width: broom.size.width, height: 15))
      d.layers.contents(layer, broom.image)
      layer.contentsScale = d.ink
    }
    let lineEnd = end - 8
    if lineEnd > lineStart {
      let hair = d.group("line.hair", in: g, frame: CGRect(x: lineStart, y: mid - 0.25, width: lineEnd - lineStart, height: 0.5))
      d.layers.color(hair, "backgroundColor", d.cg(t.text.withAlphaComponent(t.text.alphaComponent * 0.14)))
    }
  }

  /// The regular page toolbar stays above the site in every onboarding preview.
  private func page(_ d: PreviewDraw, _ t: PreviewTheme) {
    let frame = pageRect
    let width = frame.width, height = frame.height
    let rowMid = barHeight / 2 - Metrics.topBarRowLift
    let g = d.group("page", in: base.content, frame: frame)
    targets.append((part: .page, layer: g))
    let local = CGRect(origin: .zero, size: frame.size)
    let shadow = d.group("page.shadow", in: g, frame: local)
    shadow.shadowPath = Shapes.continuous(local, radius: 10)
    shadow.shadowColor = NSColor.black.cgColor
    shadow.shadowOpacity = 0.12
    shadow.shadowRadius = 2
    shadow.shadowOffset = CGSize(width: 0, height: PreviewShadow.down)
    let card = d.group("page.card", in: g, frame: local)
    card.masksToBounds = true
    card.cornerRadius = 10
    card.cornerCurve = .continuous
    d.layers.color(card, "backgroundColor", d.cg(t.page))

    let bar = d.group("page.bar", in: card, frame: CGRect(x: 0, y: 0, width: width, height: barHeight))
    d.layers.color(bar, "backgroundColor", d.cg(t.pageBar))
    let plate = Metrics.topBarButtonMaxWidth
    let pitch = plate + Metrics.topBarPlateGap
    var leading = TopBar.cardInset
    func button(_ name: String, x: CGFloat, size: CGFloat = Metrics.topBarSymbolSize) {
      d.ink("page.bar." + name, d.symbol(name, size: size, color: t.icon), in: bar, center: CGPoint(x: x + plate / 2, y: rowMid))
    }
    if let edge = spec.strip {
      if edge == .bottom { leading = Self.lightsFrame(y: 0).maxX + TopBar.lightsGap - frame.minX }
      button(edge.placement.toggleSymbol, x: leading)
      leading += pitch
    }
    for name in ["chevron.left", "chevron.right", "arrow.clockwise"] {
      button(name, x: leading, size: name == "arrow.clockwise" ? 16 : 14)
      leading += pitch
    }
    leading += TitlePill.unifiedNavGap - Metrics.topBarPlateGap
    var trailing = width - TopBar.cardInset
    if spec.strip == nil && !right {
      pageActions(in: bar, endingAt: trailing, y: rowMid, d, t)
      trailing -= 2 * pitch
    }
    button("puzzlepiece.extension", x: trailing - plate)
    button("link", x: trailing - plate - pitch)
    let (icon, address): (SetupPreviewSpec.Icon, String) = switch spec.page {
    case let .image(asset, pageIcon, title): (pageIcon, asset == "signin-page-airbnb" ? "www.airbnb.com/s/Lisbon" : title)
    case .newPage: (.dew, "New Page")
    case .adDemo: (.asset("crumb"), "crumb.example/pasteis-de-nata")
    }
    PreviewFavicon.draw("page.bar.icon", icon, in: bar, origin: CGPoint(x: leading, y: rowMid - Metrics.faviconSize / 2), d: d)
    leading += Metrics.faviconSize + Metrics.topBarPlateGap
    let parts = address.split(separator: "/", maxSplits: 1)
    let room = max(0, trailing - 2 * pitch - leading - Metrics.appMargin)
    if let host = parts.first, let label = d.text(String(host), size: 13, weight: .medium, color: t.icon, maxWidth: room) {
      d.ink("page.bar.title", label, in: bar, origin: CGPoint(x: leading, y: rowMid - label.size.height / 2))
      if parts.count == 2, room > label.size.width + 12,
         let path = d.text("/" + parts[1], size: 13, color: t.icon, maxWidth: room - label.size.width) {
        d.ink("page.bar.path", path, in: bar, origin: CGPoint(x: leading + label.size.width, y: rowMid - path.size.height / 2), opacity: 0.7)
      }
    }
    if let tint = spec.frameTint {
      let tintLayer = d.group("page.bar.tint", in: bar, frame: CGRect(x: 0, y: 0, width: width, height: barHeight))
      d.layers.color(tintLayer, "backgroundColor", d.cg(tint.nsColor))
    }

    let area = CGRect(x: 0, y: barHeight, width: width, height: height - barHeight)
    switch spec.page {
    case .image(let asset, _, _):
      let clip = d.group("page.image", in: card, frame: area)
      clip.masksToBounds = true
      if let image = NSImage(named: asset), image.size.width > 0, image.size.height > 0 {
        // `.aspectRatio(contentMode: .fill)` in the area, from its top.
        let k = max(area.width / image.size.width, area.height / image.size.height)
        let w = image.size.width * k, h = image.size.height * k
        let picture = d.layers.layer("page.image.picture", in: clip, frame: CGRect(x: (area.width - w) / 2, y: 0, width: w, height: h)) { StillLayer() }
        d.layers.contents(picture, PreviewInk.asset(asset, image: image, points: CGSize(width: w, height: h), appearance: d.appearance, scale: d.ink))
        picture.contentsGravity = .resize
        picture.minificationFilter = .trilinear
      }
    case .newPage:
      // The day's picture, Personal too (`NewPageLook`).
      let look = NewPageBackdrop.pick(on: Date()).look(dark: t.dark)
      // A look with a picture (the day's dithered art, `BackdropArt`) draws it instead of the gradient, aspect fill
      // with no smoothing in the page's frame, clipped, as `NewPage` does. The image lands aspect fill, centered, its
      // edges on the screen's pixels in the window's own points (the preview is scaled after its layout), the picture
      // stretched to that frame (`NewPage.filledFrame`; Core Animation's aspect fill put the dots' columns on other
      // pixels every few dots).
      if let art = look.picture {
        let clip = d.group("page.new.clip", in: card, frame: area)
        clip.masksToBounds = true
        let frame = NewPage.filledFrame(width: art.image.width, height: art.image.height, in: CGRect(origin: .zero, size: area.size),
                                            scale: window?.backingScaleFactor ?? 2)
        let picture = d.layers.layer("page.new.picture", in: clip, frame: frame) { StillLayer() }
        picture.contentsGravity = .resize
        picture.magnificationFilter = .nearest
        picture.minificationFilter = .nearest
        d.layers.contents(picture, art.image)
        break
      }
      // The New Page backdrop in the page's frame, clipped (no safe-area reach), drawn as the New Page draws it on the
      // chosen route (`DEW_RENDER`), in the preview's own frame and at the preview's pixel scale. `public` (the
      // default): the app's Metal shader (`GradientMetal`), never opaque, pinned top-left, as `NewPage` (the default
      // never reaches RenderBox, and Core Animation's gradient in its place differs by about 64k px a setup capture).
      // `renderbox`: RenderBox itself. `cg`: Core Animation's gradient.
      let fill = NewPage.fill(look, in: area.size)
      if GradientPath.chosen == .public {
        let backdrop = d.layers.layer("page.new", in: card, frame: area) { PreviewPublicGradient.make() }
        backdrop.show(fill, size: area.size, scale: d.ink)
        break
      }
      let backdrop = d.layers.layer("page.new", in: card, frame: area) { SwiftUIGradient.layer() ?? StillGradientLayer() }
      if let gradient = backdrop as? CAGradientLayer {
        PreviewNewPage.paint(gradient, look: look, size: area.size)
      } else {
        backdrop.masksToBounds = true
        if backdrop.contentsScale != d.ink { backdrop.contentsScale = d.ink; backdrop.setNeedsDisplay() }
        SwiftUIGradient.set(fill, on: backdrop)
      }
    case .adDemo:
      drawAdDemo(area: area, in: card, t: t, d: d)
    }
    if spec.page != .adDemo {
      adProbe.isHidden = true
      notePort.isHidden = true
    }
  }

  /// Browse in peace's made-up recipe blog (SetupAdDemoPage.swift's `PreviewAdPage`): the site's bar, the post's title and
  /// byline, the loud spam ad between them and the text while the blocker is off (gone with it on), the tarts' picture and
  /// the first paragraphs. Drawn, nothing loaded.
  private func drawAdDemo(area: CGRect, in card: CALayer, t: PreviewTheme, d: PreviewDraw) {
    let page = d.group("page.ad", in: card, frame: area)
    page.masksToBounds = true
    let margin: CGFloat = 28
    let width = area.width - 2 * margin
    d.shape("page.ad.dot", in: page, frame: CGRect(x: margin, y: (52 - 14) / 2, width: 14, height: 14),
            path: CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 14, height: 14), transform: nil),
            fill: NSColor(srgbRed: 0.93, green: 0.66, blue: 0.24, alpha: 1))
    let serif = { (size: CGFloat, weight: NSFont.Weight) -> NSFont in
      let font = NSFont.systemFont(ofSize: size, weight: weight)
      return font.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? font
    }
    let site = PreviewInk.text("Crumb & Custard", font: serif(15, .bold), color: t.text, appearance: d.appearance, scale: d.ink)
    d.ink("page.ad.site", site, in: page, origin: CGPoint(x: margin + 14 + 8, y: (52 - (site?.size.height ?? 0)) / 2))
    var x = area.width - margin
    for (k, link) in ["About", "Travel", "Recipes"].enumerated() {
      guard let drawn = d.text(link, size: 12, weight: .medium, color: t.muted) else { continue }
      x -= drawn.size.width
      d.ink("page.ad.link\(k)", drawn, in: page, origin: CGPoint(x: x, y: (52 - drawn.size.height) / 2))
      x -= 8
    }
    d.group("page.ad.rule", in: page, frame: CGRect(x: margin, y: 52, width: width, height: 1)).backgroundColor = d.cg(t.text.withAlphaComponent(0.08))
    var y: CGFloat = 53 + 26
    let title = PreviewInk.text(PreviewAdPage.pageTitle, font: serif(31, .bold), color: t.text, maxWidth: width, appearance: d.appearance, scale: d.ink)
    d.ink("page.ad.title", title, in: page, origin: CGPoint(x: margin, y: y))
    y += (title?.size.height ?? 0) + 8
    let byline = d.text("By Inês Duarte · 6 min read", size: 12.5, color: t.muted)
    d.ink("page.ad.byline", byline, in: page, origin: CGPoint(x: margin, y: y))
    y += (byline?.size.height ?? 0) + 20
    let adTop = y
    if adDemo.showsAd {
      let size = PreviewAdBurst.size
      let ad = d.layers.layer("page.ad.banner", in: page, frame: CGRect(x: margin, y: y, width: size.width, height: size.height)) { StillLayer() }
      d.layers.contents(ad, PreviewAdBurst.banner(scale: d.ink))
      ad.contentsScale = d.ink
      ad.contentsGravity = .resize
      adBanner = ad
      placeProbe(adProbe, ad.frame, area: area)
      y += size.height + 22
    } else {
      placeProbe(adProbe, nil, area: area)
    }
    let hero = d.layers.layer("page.ad.hero", in: page, frame: CGRect(x: margin, y: y, width: width, height: 176)) { StillGradientLayer() }
    hero.cornerRadius = 14
    hero.cornerCurve = .continuous
    hero.colors = [d.cg(NSColor(srgbRed: 0.96, green: 0.86, blue: 0.7, alpha: 1)), d.cg(NSColor(srgbRed: 0.87, green: 0.66, blue: 0.45, alpha: 1))]
    hero.startPoint = CGPoint(x: 0, y: 0)
    hero.endPoint = CGPoint(x: 1, y: 1)
    // Three tarts on the board (`PreviewTart`), 26 apart, centered.
    let tart = PreviewAdBurst.tart(scale: d.ink)
    for k in 0..<3 {
      let x = margin + (width - (3 * 92 + 2 * 26)) / 2 + CGFloat(k) * (92 + 26)
      let layer = d.layers.layer("page.ad.tart\(k)", in: page, frame: CGRect(x: x, y: y + (176 - 92) / 2, width: 92, height: 92)) { StillLayer() }
      d.layers.contents(layer, tart)
      layer.contentsScale = d.ink
      layer.contentsGravity = .resize
    }
    y += 176 + 20
    for (k, text) in PreviewAdPage.copy.enumerated() {
      let drawn = PreviewInk.text(text, font: serif(15, .regular), color: t.text.withAlphaComponent(0.78), maxWidth: width,
                                      multiline: true, appearance: d.appearance, scale: d.ink)
      d.ink("page.ad.copy\(k)", drawn, in: page, origin: CGPoint(x: margin, y: y))
      y += (drawn?.size.height ?? 0) + 12
    }
    // "Ad blocked" on the byline's line at the page's right edge, for a moment after the pop.
    if adNoteShown {
      let check = PreviewInk.symbol("checkmark.shield.fill", pointSize: 13, weight: .semibold, color: .systemGreen, appearance: d.appearance, scale: d.ink)
      let label = PreviewInk.text("Ad blocked", font: .systemFont(ofSize: 13, weight: .semibold), color: t.text, appearance: d.appearance, scale: d.ink)
      let w = 12 + (check?.size.width ?? 0) + 6 + (label?.size.width ?? 0) + 12
      let note = d.group("page.ad.note", in: page, frame: CGRect(x: margin + width - w, y: adTop - 58 - 15, width: w, height: 30))
      note.cornerRadius = 15
      note.backgroundColor = d.cg(t.dark ? NSColor(white: 0.22, alpha: 1) : .white)
      note.shadowColor = NSColor.black.cgColor
      note.shadowOpacity = 0.16
      note.shadowRadius = 8
      note.shadowOffset = CGSize(width: 0, height: 3 * PreviewShadow.down)
      d.ink("page.ad.note.check", check, in: note, origin: CGPoint(x: 12, y: 15 - (check?.size.height ?? 0) / 2))
      d.ink("page.ad.note.label", label, in: note, origin: CGPoint(x: 12 + (check?.size.width ?? 0) + 6, y: 15 - (label?.size.height ?? 0) / 2))
      placeProbe(notePort, note.frame, area: area)
    } else {
      placeProbe(notePort, nil, area: area)
    }
  }

  /// Light only: the new page quieter, so the step's ring reads first.
  private func pageVeil(_ d: PreviewDraw, _ t: PreviewTheme) {
    guard case .newPage = spec.page, spec.pageVeil > 0, !t.dark else { return }
    let clip = d.group("veil", in: veil.content, frame: pageRect)
    clip.masksToBounds = true
    clip.cornerRadius = 10
    clip.cornerCurve = .continuous
    let white = d.group("veil.white", in: clip, frame: CGRect(x: 0, y: barHeight, width: pageRect.width, height: pageRect.height - barHeight))
    d.layers.color(white, "backgroundColor", d.cg(NSColor.white.withAlphaComponent(spec.pageVeil)))
  }

  /// The rings around what the step sets up, each with its badge touching it (`Highlight.badgeCenter`): green once it
  /// landed, keeping its symbol (SignInAppPreview.swift's `highlights` and `PreviewHighlightRing`).
  private func highlights(_ d: PreviewDraw, _ t: PreviewTheme) {
    let root = marks.content
    for (i, highlight) in spec.highlights.enumerated() {
      let lineRoom = spec.lineRoom(for: highlight)
      let rect = highlight.rect(row: row, lineRoom: lineRoom).offsetBy(dx: highlight.isWorkspaces && !row ? wsX - 11 : sx, dy: bandOffset)
      PreviewHighlightRing.draw("ring.\(i)", in: root, frame: rect, cornerRadius: highlight.isWorkspaces ? 12 : 14,
                                    done: spec.checkBadges, d: d)
      guard spec.badges else { continue }
      let center = highlight.badgeCenter(row: row, lineRoom: lineRoom).applying(.init(translationX: highlight.isWorkspaces && !row ? wsX - 11 : sx, y: bandOffset))
      let size = SetupPreviewSpec.Highlight.badgeSize
      let local = CGRect(x: 0, y: 0, width: size, height: size)
      let circle = CGPath(ellipseIn: local, transform: nil)
      let badge = d.shape("badge.\(i)", in: root, frame: CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size),
                          path: circle, fill: spec.checkBadges ? NSColor.systemGreen : SetupColors.accent)
      badge.shadowPath = circle
      badge.shadowColor = NSColor.black.cgColor
      badge.shadowOpacity = 0.2
      badge.shadowRadius = 3
      badge.shadowOffset = CGSize(width: 0, height: PreviewShadow.down)
      d.shape("badge.\(i).edge", in: badge, frame: local, path: CGPath(ellipseIn: local.insetBy(dx: 1, dy: 1), transform: nil), fill: nil,
              stroke: NSColor.white.withAlphaComponent(0.9), lineWidth: 2)
      d.ink("badge.\(i).glyph", d.symbol(highlight.badge, size: 13.5, weight: .heavy, color: spec.checkBadges ? NSColor.white : NSColor.staticBackground),
            in: badge, center: CGPoint(x: size / 2, y: size / 2))
    }
  }

  // MARK: The glass parts

  /// Lazy Search, the toast, macOS's prompt and the note while it asks: each a view at its scaled place, made, moved,
  /// or faded out and dropped as the spec says.
  private func placePanes(_ animation: Animation?) {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let t = PreviewTheme(dark: dark)
    let motion = AnimationPolicy.app(animation)

    // A glass note over the top of the page ("Imported from Arc"): a capsule 48 pt high, centered on the page, 64 pt down.
    if let text = spec.toast {
      let pane = toast ?? insert(PreviewGlassPane(), below: marks, animation: motion)
      toast = pane
      let check = PreviewInk.symbol("checkmark.circle.fill", pointSize: 22, color: .systemGreen, appearance: appearance, scale: inkScale)
      let label = PreviewInk.text(text, font: .systemFont(ofSize: 21, weight: .semibold), color: t.text, appearance: appearance, scale: inkScale)
      let width = 18 + (check?.size.width ?? 0) + 8 + (label?.size.width ?? 0) + 18
      pane.style(cornerRadius: 24, fill: (dark ? NSColor(white: 0.24, alpha: 1) : PreviewTheme.paper).withAlphaComponent(dark ? 0.92 : 0.9),
                 shadow: PreviewGlassPane.Shadow(opacity: 0.22, radius: 14, y: 5))
      pane.place(CGRect(x: pageRect.minX + (pageRect.width - width) / 2, y: 64, width: width, height: 48), scale: scale, animation: motion)
      pane.draw(ink: inkScale, appearance: appearance) { content, _ in
        var x: CGFloat = 18
        if let check {
          content.addSublayer(check.layer(origin: CGPoint(x: x, y: 24 - check.size.height / 2)))
          x += check.size.width + 8
        }
        if let label { content.addSublayer(label.layer(origin: CGPoint(x: x, y: 24 - label.size.height / 2))) }
      }
    } else if let pane = toast {
      remove(pane, animation: motion)
      toast = nil
    }

    // The Mac's Dock along the window's foot, Dew's icon in it as picked (Pick your icon).
    if case .dock(let icon) = spec.overlay {
      let view = dock ?? insert(PreviewDock(), above: marks, animation: motion)
      dock = view
      view.frame = bounds
      view.update(icon: icon, scale: scale, ink: inkScale, animation: motion)
    } else if let view = dock {
      remove(view, animation: motion)
      dock = nil
    }

    // macOS's prompt over the whole window, in its corners.
    if case .defaultBrowserAlert(let current) = spec.overlay {
      let view = alert ?? insert(DefaultBrowserAlert(app: app, current: current), above: marks, animation: motion)
      alert = view
      view.frame = bounds
      view.update(current: current, scale: scale, ink: inkScale, animation: motion)
    } else if let view = alert {
      remove(view, animation: motion)
      alert = nil
    }

  }

  /// While macOS's own prompt is up, "Answer macOS's prompt" over the window, dimmed (its own `.overlay { if … }`: faded
  /// in and out on the change's animation, whatever the window under it does).
  private func placeAsking(_ animation: Animation?) {
    let motion = AnimationPolicy.app(animation)
    if spec.overlay == .macOSAsking {
      let view = asking ?? insert(MacOSAskingOverlay(), animation: motion)
      asking = view
      view.frame = bounds
      view.update(scale: scale, ink: inkScale)
    } else if let view = asking {
      remove(view, animation: motion)
      asking = nil
    }
  }

  /// `view` into the stack, faded in on the change's animation.
  private func insert<V: NSView>(_ view: V, above: NSView? = nil, below: NSView? = nil, animation: Animation?) -> V {
    if let above { stage.addSubview(view, positioned: .above, relativeTo: above) } else if let below {
      stage.addSubview(view, positioned: .below, relativeTo: below)
    } else {
      addSubview(view)
    }
    if let animation, let layer = view.layer {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.opacity = 0
      CATransaction.commit()
      LayerMotion.set(layer, "opacity", to: 1, animation: animation)
    }
    return view
  }

  /// Fades `view` out on the change's animation, then drops it.
  private func remove(_ view: NSView, animation: Animation?) {
    guard let animation, let layer = view.layer else { return view.removeFromSuperview() }
    LayerMotion.set(layer, "opacity", to: 0, animation: animation)
    view.alphaValue = 0
    DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak view] in view?.removeFromSuperview() }
  }

  // MARK: The intro

  /// Each part as far in as the intro has brought it (`signInReveal`): only layer opacity, transform and blur change.
  private func applyReveal() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for target in targets {
      let state = reveal.state(target.part)
      let id = ObjectIdentifier(target.layer)
      guard applied[id] != state else { continue }
      applied[id] = state
      SignInReveal.apply(state, to: target.layer)
    }
    CATransaction.commit()
  }
}

private extension SetupPreviewSpec {
  /// Every icon it shows (to follow the favicons' cache).
  var allIcons: [Icon] {
    var icons = favorites.compactMap { $0 }
    func add(_ item: Item) {
      switch item {
      case .page(let icon, _, _, _, _): icons.append(icon)
      case .folder(_, _, let pages): pages.forEach(add)
      case .newPage: break
      }
    }
    items.forEach(add)
    if case .image(_, let icon, _) = page { icons.append(icon) }
    return icons
  }
}

// MARK: - The window's parts

/// A page's row (SignInAppPreview.swift's `PreviewPageRow`): its 36 pt pill in a 40 pt row (embossed when selected), its
/// favicon, its title (15 pt, one line) and a pin. `iconX`: the favicon's center from the pill's left edge (a page's
/// `Metrics.tabContentInset` + half a favicon; 20 in a folder's card). A subpage: the parent's dots, then its favicon
/// `Metrics.subTabIndent` further in.
@MainActor
enum PreviewPageRow {
  static func draw(_ key: String, in parent: CALayer, frame: CGRect, theme t: PreviewTheme, favicon: SetupPreviewSpec.Icon, title: String,
                   // text-size: intro (plays at Default)
                   pinned: Bool = false, selected: Bool = false, iconX: CGFloat = Metrics.tabContentInset + Metrics.faviconSize / 2,
                   child: Bool = false, selectedFill: NSColor, d: PreviewDraw) {
    let pillHeight = Metrics.tabPillHeight  // text-size: intro
    let pill = d.group(key, in: parent, frame: CGRect(x: frame.minX, y: frame.minY + (frame.height - pillHeight) / 2, width: frame.width,
                                                      height: pillHeight))
    let width = frame.width
    let middle = pillHeight / 2
    let indent = child ? Metrics.subTabIndent : 0
    if selected { PreviewEmbossed.draw("\(key).pill", in: pill, frame: CGRect(x: 0, y: 0, width: width, height: pillHeight), fill: selectedFill, d: d) }
    if child, let dots = d.text("⁚", size: 13, weight: .bold, color: t.muted) {
      d.ink("\(key).dots", dots, in: pill, origin: CGPoint(x: iconX - 3, y: middle - dots.size.height / 2))
    }
    let size = Metrics.faviconSize  // text-size: intro
    PreviewFavicon.draw("\(key).icon", favicon, in: pill, origin: CGPoint(x: iconX + indent - size / 2, y: middle - size / 2), d: d)
    let x = iconX + indent + 17.5
    if let label = d.text(title, size: 15, color: t.text, maxWidth: max(0, width - x - (pinned ? 34 : 10))) {
      d.ink("\(key).title", label, in: pill, origin: CGPoint(x: x, y: middle - label.size.height / 2))
    }
    // Design exception P4 (X12): the intro's picture pins pinned rows as the app does.
    if pinned, let pin = d.symbol("dew.pin.fill", size: 11, weight: .medium, color: t.muted) {
      d.ink("\(key).lock", pin, in: pill, origin: CGPoint(x: width - 14 - pin.size.width, y: middle - pin.size.height / 2))
    }
  }
}

/// A favicon in the preview, clipped as the sidebar clips them (SignInAppPreview.swift's `PreviewFavicon`): a bundled one
/// (`signin-fav-<name>`), a page's (the app's favicon cache, else Google's service for the site, as the sidebar's rows;
/// `app.fill` at 10 % while it's looked for, the Dew mark when it has none), or the Dew mark of the app icon pick
/// (`DewMarkImage`, in the preview's Light or Dark). Favicons that vanish on dark
/// glass (a dark mark on no plate) sit on a small white plate in dark, at 78 %.
@MainActor
enum PreviewFavicon {
  private static let darkInk: Set<String> = ["verge", "perplexity", "x", "github", "notion"]
  /// A dark mark on its white plate in dark: the logo at 78 % of the plate.
  static let plateInset: CGFloat = 0.78

  static func needsPlate(_ icon: SetupPreviewSpec.Icon) -> Bool {
    switch icon {
    case .asset(let name): return darkInk.contains(name)
    case .site(let page, _): return SetupPreviewSpec.bundledFavicon(for: page).map(darkInk.contains) ?? false
    case .dew: return false
    }
  }

  /// The icons a `PreviewWindow` build draws from (`PreviewIcons`, read in its observation), set for the build's
  /// length: its parts and the panes it updates (Lazy Search's) never read the cache or the logo pick themselves.
  static var building: PreviewIcons?

  /// What a site's icon shows now: its picture, still looked for, or none (the cache is observable: read in an observation,
  /// it follows the icon loading).
  static func siteIcon(page: URL?, favicon: URL?) -> FaviconLoader.RowIcon {
    FaviconLoader.shared.rowIcon(engineImage: nil, faviconURL: favicon, pageURL: page, isPrivate: false)
  }

  @discardableResult
  // text-size: intro (plays at Default)
  static func draw(_ key: String, _ icon: SetupPreviewSpec.Icon, size: CGFloat = Metrics.faviconSize, in parent: CALayer, origin: CGPoint,
                   d: PreviewDraw) -> CALayer {
    let plate = d.dark && needsPlate(icon)
    let box = d.group(key, in: parent, frame: CGRect(origin: origin, size: CGSize(width: size, height: size)))
    box.masksToBounds = true
    box.cornerRadius = Metrics.faviconCornerRadius * size / Metrics.faviconSize  // text-size: intro
    box.cornerCurve = .continuous
    d.layers.color(box, "backgroundColor", plate ? NSColor.white.cgColor : nil)
    let inner = plate ? size * plateInset : size
    let points = CGSize(width: inner, height: inner)
    var opacity: CGFloat = 1
    let contents: CGImage?
    switch icon {
    case .asset(let name):
      let image = NSImage(named: "signin-fav-\(name)")
      contents = image.flatMap { PreviewInk.asset("signin-fav-\(name)", image: $0, points: points, appearance: d.appearance, scale: d.ink) }
    case .dew:
      contents = dewMark(points: inner, d: d)
    case let .site(page, favicon):
      switch building.map({ $0.sites[icon] ?? .loading }) ?? siteIcon(page: page, favicon: favicon) {
      case .image(let image):
        contents = PreviewInk.picture(image, points: points, appearance: d.appearance, scale: d.ink)
      case .loading:
        opacity = 0.1
        contents = SymbolImages.image("app.fill", pointSize: inner, color: .labelColor, appearance: d.appearance, scale: d.ink)?.image
      case .none:
        contents = dewMark(points: inner, d: d)
      }
    }
    let picture = d.layers.layer("\(key).image", in: box, frame: CGRect(x: (size - inner) / 2, y: (size - inner) / 2, width: inner, height: inner),
                                 opacity: opacity) { StillLayer() }
    d.layers.contents(picture, contents)
    picture.contentsGravity = .resize
    picture.minificationFilter = .trilinear
    return box
  }

  /// The Dew mark of the app icon pick (`DewMarkImage`), in the preview's own Light or Dark.
  static func dewMark(points: CGFloat, d: PreviewDraw) -> CGImage? {
    let logo = building?.logo ?? PreviewIcons.Logo.now
    return DewMarkImage.image(points: points, icon: logo.choice, appearance: d.appearance, scale: d.ink)
  }
}

/// What the preview's icons show, read in `PreviewWindow`'s observation and kept: each site icon's
/// state from the favicon cache (its picture, still looked for: the `app.fill` stand-in, or none: the Dew mark) and the app
/// icon pick, whose Dew mark stands for Dew.
struct PreviewIcons: Equatable {
  var sites: [SetupPreviewSpec.Icon: FaviconLoader.RowIcon] = [:]
  var logo = Logo()

  struct Logo: Equatable {
    var choice = "dew"
    var macDark = false

    @MainActor static var now: Logo {
      let icons = AppIconController.shared
      return Logo(choice: icons.choice.rawValue, macDark: icons.macDark)
    }
  }

  /// Reads them now (inside an observation, it follows the cache and the pick).
  @MainActor static func read(_ shown: [SetupPreviewSpec.Icon]) -> PreviewIcons {
    var icons = PreviewIcons(logo: .now)
    for icon in shown {
      guard case let .site(page, favicon) = icon else { continue }
      icons.sites[icon] = PreviewFavicon.siteIcon(page: page, favicon: favicon)
    }
    return icons
  }
}

/// The selected page and the favorite tiles (SignInAppPreview.swift's `PreviewEmbossed`): the fill, light just inside the
/// top edge (white 55 % fading out by the middle, 1 pt), a shadow past the bottom and right edges (black 14 %, r1.5,
/// 0.5 right and 1 down).
@MainActor
enum PreviewEmbossed {
  static func draw(_ key: String, in parent: CALayer, frame: CGRect, fill: NSColor, cornerRadius: CGFloat = Metrics.tabRowCornerRadius,
                   d: PreviewDraw) {
    let local = CGRect(origin: .zero, size: frame.size)
    let path = Shapes.continuous(local, radius: cornerRadius)
    let body = d.shape(key, in: parent, frame: frame, path: path, fill: fill)
    body.shadowPath = path
    body.shadowColor = NSColor.black.cgColor
    body.shadowOpacity = 0.14
    body.shadowRadius = 1.5
    body.shadowOffset = CGSize(width: 0.5, height: PreviewShadow.down)
    let light = PreviewStroke.gradient("\(key).light", in: body, frame: local, cornerRadius: cornerRadius, lineWidth: 1,
                                           colors: [NSColor.white.withAlphaComponent(0.55), NSColor.white.withAlphaComponent(0)], d: d)
    light.startPoint = CGPoint(x: 0.5, y: 0)
    light.endPoint = CGPoint(x: 0.5, y: 0.5)
  }
}

/// A favorite tile's chip in the favorites' emboss (SignInAppPreview.swift's `.fill(…).embossed()`, Embossed.swift's
/// `EmbossedEdges`): the shadow outside the shape only (black 11.5 % light / 45 % dark, blur 1.5, 0.75 right and 1.25
/// down), the fill, and the light inside the edge, the shadow and the light as `Emboss`'s baked pictures at the
/// picture's ink scale. A layer shadow under the translucent chip (42 % white) showed through it, grayer on screen than
/// in the theme cards' stills (`render(in:)` blurs a shadow in device pixels, unscaled), so their live copy and still
/// parted (19–20 % of Light's, Magic's and Personal's pixels).
@MainActor
enum PreviewFavoriteEmboss {
  /// The chip's light fill over the sidebar's glass: white 42 % light, 6 % dark.
  static func fill(dark: Bool) -> NSColor { NSColor.white.withAlphaComponent(dark ? 0.06 : 0.42) }

  static func draw(_ key: String, in parent: CALayer, frame: CGRect, fill: NSColor, cornerRadius: CGFloat = Metrics.tabRowCornerRadius,
                   d: PreviewDraw) {
    let reach = Emboss.reach
    if let image = Emboss.shadowImage(size: frame.size, cornerRadius: cornerRadius, dark: d.dark, scale: d.ink) {
      picture("\(key).shadow", image, in: parent,
              origin: CGPoint(x: frame.minX - reach, y: frame.minY - reach), scale: d.ink, d: d)
    }
    d.shape("\(key).chip", in: parent, frame: frame, path: Shapes.continuous(CGRect(origin: .zero, size: frame.size), radius: cornerRadius),
            fill: fill)
    if let image = Emboss.lightImage(size: frame.size, cornerRadius: cornerRadius, dark: d.dark, scale: d.ink) {
      picture("\(key).light", image, in: parent, origin: frame.origin, scale: d.ink, d: d)
    }
  }

  private static func picture(_ key: String, _ image: CGImage, in parent: CALayer, origin: CGPoint, scale: CGFloat, d: PreviewDraw) {
    let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
    let layer = d.layers.layer(key, in: parent, frame: CGRect(origin: origin, size: size)) { StillLayer() }
    d.layers.contents(layer, image)
    layer.contentsScale = scale
    layer.contentsGravity = .resize
  }
}

/// A folder's card, very slightly carved in (SignInAppPreview.swift's `PreviewCarvedCard`, the emboss turned inside out):
/// a soft shadow just inside its top and left edges (a 3 pt black line on the edge, 55 % dark / 13 % light, blurred 1.6,
/// moved 0.6 right and 1.1 down, inside the shape only), and a thin light just inside its bottom edge (0.75 pt, white
/// from nothing at the middle to 9 % dark / 60 % light at the bottom).
@MainActor
enum PreviewCarvedCard {
  static func draw(_ key: String, in parent: CALayer, frame: CGRect, fill: NSColor, cornerRadius: CGFloat, d: PreviewDraw) {
    let local = CGRect(origin: .zero, size: frame.size)
    let path = Shapes.continuous(local, radius: cornerRadius)
    let body = d.shape(key, in: parent, frame: frame, path: path, fill: fill)
    let inner: CALayer = d.layers.layer("\(key).inner", in: body, frame: local) { () -> CALayer in
      let layer = StillLayer()
      layer.mask = StillShapeLayer()
      return layer
    }
    if let mask = inner.mask as? CAShapeLayer {
      mask.frame = local
      mask.path = path
      mask.fillColor = NSColor.black.cgColor
    }
    let line = d.shape("\(key).inner.line", in: inner, frame: local, path: Shapes.continuous(local.offsetBy(dx: 0.6, dy: 1.1), radius: cornerRadius),
                       fill: nil, stroke: NSColor.black.withAlphaComponent(d.dark ? 0.55 : 0.13), lineWidth: 3)
    if line.filters == nil { line.filters = PreviewInk.blur(1.6).map { [$0] } }
    let rim = PreviewStroke.gradient("\(key).rim", in: body, frame: local, cornerRadius: cornerRadius, lineWidth: 0.75,
                                         colors: [NSColor.white.withAlphaComponent(0), NSColor.white.withAlphaComponent(d.dark ? 0.09 : 0.6)], d: d)
    rim.startPoint = CGPoint(x: 0.5, y: 0.5)
    rim.endPoint = CGPoint(x: 0.5, y: 1)
  }
}

/// A gradient border: a gradient seen through the line just inside a rounded rect.
@MainActor
enum PreviewStroke {
  static func gradient(_ key: String, in parent: CALayer, frame: CGRect, cornerRadius: CGFloat, lineWidth: CGFloat, colors: [NSColor],
                       d: PreviewDraw) -> CAGradientLayer {
    let layer: CAGradientLayer = d.layers.layer(key, in: parent, frame: frame) { () -> CAGradientLayer in
      let gradient = StillGradientLayer()
      let mask = StillShapeLayer()
      mask.fillColor = nil
      mask.strokeColor = NSColor.black.cgColor
      gradient.mask = mask
      return gradient
    }
    layer.colors = colors.map { d.cg($0) }
    if let mask = layer.mask as? CAShapeLayer {
      let local = CGRect(origin: .zero, size: frame.size)
      mask.frame = local
      mask.lineWidth = lineWidth
      mask.path = Shapes.continuous(local.insetBy(dx: lineWidth / 2, dy: lineWidth / 2), radius: max(0, cornerRadius - lineWidth / 2))
    }
    return layer
  }
}

/// The ring around what a setup step sets up (SignInAppPreview.swift's `PreviewHighlightRing`): a soft glow (its color
/// at 30 %, r6) and a 1.5 pt line inside the shape, the brand's mandarin (green once it landed). In dark, brighter and
/// solid: at 65 % the orange went amber-brown and the green olive on the dark sidebar.
@MainActor
enum PreviewHighlightRing {
  static let doneColor = NSColor(srgbRed: 0.2, green: 0.78, blue: 0.35, alpha: 1)

  static func draw(_ key: String, in parent: CALayer, frame: CGRect, cornerRadius: CGFloat = 14, done: Bool = false, d: PreviewDraw) {
    let color = done ? doneColor : SetupColors.accent
    let local = CGRect(origin: .zero, size: frame.size)
    let ring = d.shape(key, in: parent, frame: frame, path: Shapes.continuous(local.insetBy(dx: 0.75, dy: 0.75), radius: max(0, cornerRadius - 0.75)),
                       fill: nil, stroke: color.opacity(d.dark ? 1 : 0.65), lineWidth: 1.5)
    d.layers.color(ring, "shadowColor", d.cg(color.opacity(0.3)))
    ring.shadowOpacity = 1
    ring.shadowRadius = 6
    ring.shadowOffset = .zero
  }
}

/// A workspace's icon (SignInAppPreview.swift's `PreviewWorkspaceIcon`): an SF Symbol's name at 80 % of the size, or an
/// emoji at the size.
@MainActor
enum PreviewWorkspaceIcon {
  static func drawn(_ icon: String, size: CGFloat = 21, color: NSColor, d: PreviewDraw) -> PreviewInk.Drawn? {
    if icon.unicodeScalars.allSatisfy({ $0.isASCII }), NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil {
      return d.symbol(icon, size: size * 0.8, color: color)
    }
    return d.text(icon, size: size, color: color)
  }
}

/// Dew's new page in the preview: the day's gradient (the new page's own, `NewPageBackdrop.pick(on:)` in the preview's
/// appearance, 33 samples so it mixes in sRGB like CSS), nothing over it. It never touches the palette (the real new
/// page, `NewPage`, gives it its wallpaper's colors).
@MainActor
enum PreviewNewPage {
  static func paint(_ gradient: CAGradientLayer, look: NewPageBackdrop.Look, size: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    let count = 33
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    gradient.colors = (0..<count).map { index -> CGColor in
      let c = look.color(at: Double(index) / Double(count - 1))
      return CGColor(colorSpace: space, components: [CGFloat(c.r), CGFloat(c.g), CGFloat(c.b), CGFloat(c.a)]) ?? CGColor(gray: 0, alpha: 1)
    }
    gradient.locations = (0..<count).map { NSNumber(value: Double($0) / Double(count - 1)) }
    switch look.shape {
    case .linear(let degrees):
      let (ray, length) = NewPageBackdrop.Look.ray(degrees: degrees, in: size)
      let half = CGVector(dx: ray.dx * length / 2, dy: ray.dy * length / 2)
      gradient.type = .axial
      gradient.startPoint = CGPoint(x: (size.width / 2 - half.dx) / size.width, y: (size.height / 2 - half.dy) / size.height)
      gradient.endPoint = CGPoint(x: (size.width / 2 + half.dx) / size.width, y: (size.height / 2 + half.dy) / size.height)
    case let .radial(center, radii):
      gradient.type = .radial
      gradient.startPoint = center
      gradient.endPoint = CGPoint(x: center.x + radii.width, y: center.y + radii.height)
    }
  }
}

/// The preview's New Page backdrop on the public route: `NewPage`'s public picture (the app's Metal shader doing
/// RenderBox's arithmetic, `GradientMetal`; the CPU only for a shape it doesn't port) for the page's frame at the
/// preview's pixel scale. It's never opaque and its picture is pinned top-left; it's drawn again only when the fill,
/// the size or the scale changes (each step of the setup builds the picture again).
@MainActor
final class PreviewPublicGradient: StillLayer {
  private var drawn: (fill: SwiftUIGradient.Fill, pixels: Int, height: Int, scale: CGFloat)?

  static func make() -> PreviewPublicGradient {
    GradientMetal.warmUp()
    let layer = PreviewPublicGradient()
    layer.isOpaque = false
    layer.contentsGravity = .topLeft
    layer.masksToBounds = true
    return layer
  }

  func show(_ fill: SwiftUIGradient.Fill, size: CGSize, scale: CGFloat) {
    guard size.width > 0, size.height > 0 else { return }
    let pixels = (width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)))
    if let drawn, drawn.fill == fill, drawn.pixels == pixels.width, drawn.height == pixels.height, drawn.scale == scale { return }
    GradientPath.draw(pixels) {
      if let out = GradientMetal.render(fill, pixels: pixels, scale: scale) {
        contents = out.surface
        return "metal"
      }
      contents = PublicGradient.image(fill, pixels: pixels, scale: scale)
      return "cpu"
    }
    contentsScale = scale
    drawn = (fill, pixels.width, pixels.height, scale)
  }
}

// MARK: - The kit the picture is drawn with

/// A flipped, layer-backed view (its sublayers top-down).
@MainActor
final class PreviewFlipped: NSView {
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// An old copy of the window fading out in a blur swap (`PreviewWindow.swapBlur`): its bitmap on a layer of its own
/// (AppKit owns the view's own layer's contents), the blur, if any, on the view's layer.
@MainActor
final class PreviewGhost: NSView {
  private let picture = StillLayer()

  init(image: CGImage) {
    super.init(frame: .zero)
    wantsLayer = true
    layerUsesCoreImageFilters = true
    picture.contents = image
    picture.contentsGravity = .resize
    layer?.addSublayer(picture)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    picture.frame = bounds
  }
}

/// A layer tree in the window's points, scaled to the view from its top left: `content` holds it, its top left at the
/// view's.
@MainActor
final class PreviewCanvas: NSView {
  let content = StillLayer()
  var scale: CGFloat = 1 { didSet { if scale != oldValue { needsLayout = true } } }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layerUsesCoreImageFilters = true
    content.anchorPoint = .zero
    layer?.addSublayer(content)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let s = max(0.0001, scale)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    content.bounds = CGRect(x: 0, y: 0, width: bounds.width / s, height: bounds.height / s)
    content.position = .zero
    content.transform = CATransform3DMakeScale(s, s, 1)
    CATransaction.commit()
  }
}

/// A glass shape inside the picture (`shape.fill(color).liquidGlass(in: shape).shadow(…)`): our glass, the fill over
/// it, and what it shows above the fill (`draw`, in its own window points). Sizes are the window's, scaled by `place`.
///
/// The shadow reaches each layer under it on its own, not the shape as one group (a probe of the Lazy Search panel on
/// macOS 27). The glass's platform view casts the color as given (here `shadowLayer`, under the glass); the fill's
/// layer casts it times the fill's alpha, from its own see-through fill, so Core Animation takes that alpha off again,
/// and it lies over the glass, under the fill. The fill is therefore a layer of its own over the glass, not the glass's
/// content. (The edge line's shadow, a hundredth as strong, is left out.) With `glass: false` only the fill casts.
@MainActor
final class PreviewGlassPane: NSView {
  /// `PreviewFlipped`'s face (flipped, no hits) for the fill over the glass.
  private final class Fill: GlassFillView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  struct Shadow: Equatable {
    var opacity: Float
    var radius: CGFloat
    var y: CGFloat
  }

  private let shadowView = PreviewFlipped()
  private let shadowLayer = StillLayer()
  private var glass: GlassView?
  /// The fill over the glass, casting its own shadow: a `GlassFillView`, so a theme switch changes it at once.
  private let fill = Fill()
  let canvas = PreviewCanvas()
  private var cornerRadius: CGFloat = 0
  private var fillColor: NSColor = .clear
  private var paneShadow: Shadow?
  private var scale: CGFloat = 1

  /// `glass: false`: the fill alone, drawn (the Dock's name label).
  init(glass: Bool = true) {
    super.init(frame: .zero)
    wantsLayer = true
    shadowView.wantsLayer = true
    shadowView.layer?.addSublayer(shadowLayer)
    addSubview(shadowView)
    fill.wantsLayer = true
    if glass {
      let view = GlassView()
      addSubview(view)
      self.glass = view
    }
    addSubview(fill)
    addSubview(canvas)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Its shape (`cornerRadius` in window points), the fill in the glass, and the shadow (window points too).
  func style(cornerRadius: CGFloat, fill color: NSColor, shadow: Shadow?) {
    self.cornerRadius = cornerRadius
    fillColor = color
    self.paneShadow = shadow
    needsLayout = true
  }

  /// At `rect` (window points) in the picture drawn at `scale`, moved on `animation`.
  func place(_ rect: CGRect, scale: CGFloat, animation: Animation?) {
    self.scale = scale
    canvas.scale = scale
    let target = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
    if frame == .zero { frame = target } else { LayerMotion.set(self, frame: target, animation: animation) }
    needsLayout = true
  }

  /// What it shows over its fill, drawn afresh (`content` in window points, `ink` pixels per point).
  func draw(ink: CGFloat, appearance: NSAppearance, _ body: (CALayer, CGFloat) -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    canvas.content.sublayers = nil
    body(canvas.content, ink)
    CATransaction.commit()
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let radius = min(cornerRadius * scale, min(bounds.width, bounds.height) / 2)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shadowView.frame = bounds
    shadowLayer.frame = bounds
    if let shadow = paneShadow, glass != nil {
      shadowLayer.shadowPath = Shapes.continuous(bounds, radius: radius)
      shadowLayer.shadowColor = NSColor.black.cgColor
      shadowLayer.shadowOpacity = shadow.opacity
      shadowLayer.shadowRadius = shadow.radius * scale
      shadowLayer.shadowOffset = CGSize(width: 0, height: shadow.y * scale * PreviewShadow.down)
    } else {
      shadowLayer.shadowOpacity = 0
    }
    if let glass {
      glass.frame = bounds
      glass.cornerRadius = radius
    }
    fill.frame = bounds
    let fillCG = fillColor.cgColor(in: appearance)
    fill.layer?.backgroundColor = fillCG
    fill.layer?.cornerRadius = radius
    fill.layer?.cornerCurve = .continuous
    fill.layer?.masksToBounds = false
    if let shadow = paneShadow, let layer = fill.layer {
      // The fill's own shadow color: the shadow's black at its opacity times the fill's alpha.
      layer.shadowColor = NSColor.black.withAlphaComponent(CGFloat(shadow.opacity) * fillCG.alpha).cgColor
      layer.shadowOpacity = 1
      layer.shadowRadius = shadow.radius * scale
      layer.shadowOffset = CGSize(width: 0, height: shadow.y * scale * PreviewShadow.down)
      layer.shadowPath = nil
    } else {
      fill.layer?.shadowOpacity = 0
    }
    canvas.frame = bounds
    CATransaction.commit()
  }
}

/// The picture's layers by identity: each build names every layer it shows; a layer seen before is moved and
/// recoloured on the change's animation, a new one fades in on it, and one the build no longer names fades out and goes
/// (`end`). Paths and colors change on the animation too; text and images crossfade on it. The first build draws
/// everything in place. Each layer's z order is its build order.
@MainActor
final class PreviewLayers {
  private var layers: [String: CALayer] = [:]
  private var touched: Set<String> = []
  private var fresh: Set<ObjectIdentifier> = []
  private var leaving: [ObjectIdentifier: CALayer] = [:]
  private var order: CGFloat = 0
  private var hasBuilt = false
  private(set) var animation: Animation?

  /// Starts a build under `animation` (none on the first).
  func begin(_ animation: Animation?) {
    self.animation = hasBuilt ? AnimationPolicy.app(animation) : nil
    touched = []
    fresh = []
    order = 0
    CATransaction.begin()
    CATransaction.setDisableActions(true)
  }

  /// Ends it: what it didn't name goes (a layer whose parent goes too goes with it).
  func end() {
    let gone = layers.filter { !touched.contains($0.key) }
    let goneIDs = Set(gone.values.map { ObjectIdentifier($0) })
    for (key, layer) in gone {
      layers[key] = nil
      if let parent = layer.superlayer, goneIDs.contains(ObjectIdentifier(parent)) { continue }
      drop(layer)
    }
    hasBuilt = true
    CATransaction.commit()
  }

  /// The layer named `key` in `parent` at `frame` (the parent's points) and `opacity`: made by `make` the first time.
  @discardableResult
  func layer<L: CALayer>(_ key: String, in parent: CALayer, frame: CGRect, opacity: CGFloat = 1, _ make: () -> L) -> L {
    touched.insert(key)
    order += 1
    if let existing = layers[key] as? L, existing.superlayer === parent {
      LayerMotion.set(existing, frame: frame, animation: animation)
      existing.zPosition = order
      // Unchanged: a fade under way goes on (an update that changes nothing never cuts a motion short).
      if existing.opacity != Float(opacity) { LayerMotion.set(existing, "opacity", to: opacity, animation: animation) }
      return existing
    }
    if let old = layers[key] { drop(old) }
    let made = make()
    made.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    made.bounds = CGRect(origin: .zero, size: frame.size)
    made.position = CGPoint(x: frame.midX, y: frame.midY)
    made.zPosition = order
    made.opacity = animation == nil ? Float(opacity) : 0
    parent.addSublayer(made)
    layers[key] = made
    fresh.insert(ObjectIdentifier(made))
    if animation != nil { LayerMotion.set(made, "opacity", to: opacity, animation: animation) }
    return made
  }

  /// A color property (`backgroundColor`, `fillColor`, `strokeColor`, `shadowColor`), on the animation once it's shown.
  func color(_ layer: CALayer, _ keyPath: String, _ color: CGColor?) {
    let value = color ?? CGColor.clear
    if let old = layer.value(forKeyPath: keyPath), CFEqual(old as AnyObject, value) { return }
    if animation == nil || fresh.contains(ObjectIdentifier(layer)) {
      layer.setValue(value, forKeyPath: keyPath)
      layer.removeAnimation(forKey: "dew.\(keyPath)")
      return
    }
    LayerMotion.replace(layer, keyPath, to: value, animation: animation)
  }

  /// A layer's picture (text, a glyph, an image), crossfaded on the animation once it's shown: a change under an
  /// animation fades from the old to the new.
  func contents(_ layer: CALayer, _ image: CGImage?) {
    let old = layer.contents
    if let old, let image, (old as AnyObject) === image { return }
    if old == nil, image == nil { return }
    guard let image, old != nil, animation != nil, !fresh.contains(ObjectIdentifier(layer)) else {
      layer.contents = image
      layer.removeAnimation(forKey: "dew.contents")
      return
    }
    LayerMotion.replace(layer, "contents", to: image, animation: animation)
  }

  /// A shape's path, on the animation once it's shown.
  func path(_ shape: CAShapeLayer, _ path: CGPath) {
    if let old = shape.path, old == path { return }
    if animation == nil || fresh.contains(ObjectIdentifier(shape)) {
      shape.path = path
      shape.removeAnimation(forKey: "dew.path")
      return
    }
    LayerMotion.set(shape, path: path, animation: animation)
  }

  /// Out: faded on the animation, then removed.
  private func drop(_ layer: CALayer) {
    guard let animation else { return layer.removeFromSuperlayer() }
    LayerMotion.set(layer, "opacity", to: 0, animation: animation)
    let id = ObjectIdentifier(layer)
    leaving[id] = layer
    DispatchQueue.main.asyncAfter(deadline: .now() + animation.duration) { [weak self] in
      guard let self, let layer = self.leaving.removeValue(forKey: id) else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeFromSuperlayer()
      CATransaction.commit()
    }
  }
}

/// How a build draws (the appearance, the raster scale), with the shapes it's made of, by name (`PreviewLayers`).
@MainActor
struct PreviewDraw {
  let layers: PreviewLayers
  let appearance: NSAppearance
  let dark: Bool
  /// Pixels per window point.
  let ink: CGFloat

  func cg(_ color: NSColor) -> CGColor { color.cgColor(in: appearance) }

  @discardableResult
  func group(_ key: String, in parent: CALayer, frame: CGRect, opacity: CGFloat = 1) -> CALayer {
    layers.layer(key, in: parent, frame: frame, opacity: opacity) { StillLayer() }
  }

  @discardableResult
  func shape(_ key: String, in parent: CALayer, frame: CGRect, path: CGPath, fill: NSColor?, stroke: NSColor? = nil, lineWidth: CGFloat = 0,
             opacity: CGFloat = 1) -> CAShapeLayer {
    let shape: CAShapeLayer = layers.layer(key, in: parent, frame: frame, opacity: opacity) { StillShapeLayer() }
    layers.path(shape, path)
    layers.color(shape, "fillColor", fill.map { cg($0) })
    layers.color(shape, "strokeColor", stroke.map { cg($0) })
    shape.lineWidth = lineWidth
    return shape
  }

  /// Text or a glyph in a layer of its own, its top left at `origin`.
  @discardableResult
  func ink(_ key: String, _ drawn: PreviewInk.Drawn?, in parent: CALayer, origin: CGPoint, opacity: CGFloat = 1) -> CALayer? {
    guard let drawn else { return nil }
    let layer = layers.layer(key, in: parent, frame: CGRect(origin: origin, size: drawn.size), opacity: opacity) { StillLayer() }
    layers.contents(layer, drawn.image)
    layer.contentsScale = drawn.scale
    // Unscaled while a change moves its frame (the old text and the new crossfade in place).
    layer.contentsGravity = .center
    return layer
  }

  /// The same, centered on `center`.
  @discardableResult
  func ink(_ key: String, _ drawn: PreviewInk.Drawn?, in parent: CALayer, center: CGPoint, opacity: CGFloat = 1) -> CALayer? {
    guard let drawn else { return nil }
    return ink(key, drawn, in: parent, origin: CGPoint(x: center.x - drawn.size.width / 2, y: center.y - drawn.size.height / 2), opacity: opacity)
  }

  /// `Text` in the system font, one line, truncated at `maxWidth`.
  func text(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
            maxWidth: CGFloat = .greatestFiniteMagnitude) -> PreviewInk.Drawn? {
    PreviewInk.text(string, font: .systemFont(ofSize: size, weight: weight), color: color, maxWidth: maxWidth, appearance: appearance, scale: ink)
  }

  /// `Image(systemName:)` at `.font(.system(size:weight:))`.
  func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> PreviewInk.Drawn? {
    if name.hasPrefix("panel."), let image = TopBarButton.panelImage(name, ink: color, appearance: appearance, scale: ink) {
      return PreviewInk.Drawn(image: image, size: TopBarButton.panelSize, scale: ink)
    }
    return PreviewInk.symbol(name, pointSize: size, weight: weight, color: color, appearance: appearance, scale: ink)
  }
}

/// Text, SF Symbols and pictures as layer contents for the picture, rasterised at its scale (`ink` pixels per window
/// point, so text drawn small stays sharp once scaled), each cached.
@MainActor
enum PreviewInk {
  struct Drawn {
    let image: CGImage
    /// In window points.
    let size: CGSize
    let scale: CGFloat

    /// A layer showing it, its top left at `origin`.
    func layer(origin: CGPoint) -> CALayer {
      let layer = StillLayer()
      layer.frame = CGRect(origin: origin, size: size)
      layer.contents = image
      layer.contentsScale = scale
      layer.contentsGravity = .center
      return layer
    }
  }

  private static var texts: [String: Drawn] = [:]
  private static var assets: [String: CGImage] = [:]

  /// `string` in `font` and `color` as `appearance` draws it: one line truncated at `maxWidth` (`lineLimit(1)`), or
  /// wrapped to it (`multiline`).
  static func text(_ string: String, font: NSFont, color: NSColor, maxWidth: CGFloat = .greatestFiniteMagnitude, multiline: Bool = false,
                   alignment: NSTextAlignment = .left, appearance: NSAppearance, scale: CGFloat) -> Drawn? {
    guard !string.isEmpty, maxWidth > 0 else { return nil }
    var resolved = color
    appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.extendedSRGB) ?? color }
    let key = "\(string)|\(font.fontName)|\(font.pointSize)|\(resolved.redComponent),\(resolved.greenComponent),\(resolved.blueComponent),"
      + "\(resolved.alphaComponent)|\(maxWidth)|\(multiline)|\(alignment.rawValue)|\(scale)|\(appearance.name.rawValue)"
    if let hit = texts[key] { return hit }
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    paragraph.lineBreakMode = multiline ? .byWordWrapping : .byTruncatingTail
    let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: resolved, .paragraphStyle: paragraph])
    let size: CGSize
    if multiline {
      let rect = attributed.boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
      size = CGSize(width: min(maxWidth, ceil(rect.width)), height: ceil(rect.height))
    } else {
      let natural = attributed.size()
      size = CGSize(width: min(maxWidth, ceil(natural.width)), height: ceil(natural.height))
    }
    guard let image = Raster.draw(size: size, scale: scale, appearance: appearance, {
      attributed.draw(in: CGRect(origin: .zero, size: size))
    }) else { return nil }
    if texts.count > 600 { texts.removeAll() }
    let drawn = Drawn(image: image, size: size, scale: scale)
    texts[key] = drawn
    return drawn
  }

  static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, appearance: NSAppearance,
                     scale: CGFloat) -> Drawn? {
    guard let rendered = SymbolImages.image(name, pointSize: pointSize, weight: weight, color: color, appearance: appearance, scale: scale) else {
      return nil
    }
    return Drawn(image: rendered.image, size: rendered.size, scale: rendered.scale)
  }

  /// A picture for `points` at `scale`, as `appearance` draws it (an asset's dark variant in dark): drawn at that many
  /// pixels with high-quality interpolation, as `Image(...).resizable().interpolation(.high)` draws it, so a small icon
  /// keeps its marks. (The image's own bitmap shrunk by the layer's trilinear filter averaged thin marks away in the look
  /// thumbnails, about 10 px: Spotify's bars, ChatGPT's knot came out as plain dots.)
  static func picture(_ image: NSImage, points: CGSize, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
    Raster.draw(size: points, scale: scale, appearance: appearance, fill: true) {
      NSGraphicsContext.current?.imageInterpolation = .high
      image.draw(in: CGRect(origin: .zero, size: points), from: .zero, operation: .sourceOver, fraction: 1)
    }
  }

  /// The bundled picture `name` (cached by size, scale and appearance).
  static func asset(_ name: String, image: NSImage, points: CGSize, appearance: NSAppearance, scale: CGFloat) -> CGImage? {
    let key = "\(name)|\(points.width)x\(points.height)|\(scale)|\(appearance.name.rawValue)"
    if let hit = assets[key] { return hit }
    let cg = picture(image, points: points, appearance: appearance, scale: scale)
    if assets.count > 300 { assets.removeAll() }
    assets[key] = cg
    return cg
  }

  /// A blur of `radius`: Core Image's Gaussian with the same radius.
  static func blur(_ radius: CGFloat) -> CIFilter? {
    CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
  }
}
