import AppKit
import DewCore
import QuartzCore

/// ⌘→: the right panel's side card slides in from past the window's right
/// edge and back out beside the main card, its left edge on the main card's right edge plus the handle's gutter,
/// instead of appearing at its place over the sliding main card and fading out there. The card (the side page's card,
/// or the panel glass and its side view, the kept cheat sheet) lives in this view over the window, laid out where it
/// rests when open and never moved for a ⌘→: the slide is a translation of this view's sublayers (`sublayerTransform`'s
/// x).
///
/// The main card moves on the render server (`LayerMotion`: the model takes its end at once, an additive motion runs
/// from the old value on the change's curve), and so does the slide: the translation's model takes its end at once and
/// an additive motion of the same length as the main card's edge's move runs on the same curve in the same transaction,
/// so the two edges keep the handle's gutter between them on every frame the window server draws. Nothing of the card
/// is laid out per frame and its page isn't moved or resized.
///
/// Its levitation shadow is here too, under it (`shadowView`): hidden while it slides, faded in as it lands (0.12 s,
/// ease out), gone as it starts leaving. What's drawn round it in the root (agents' glows and labels, the override dim,
/// the button-editing shield) waits until it has landed (`landed`) and goes as it starts leaving. The drag-to-split
/// drop target isn't in here: it stays the root's (its own rect and fade, no slide).
@MainActor
final class SideCardHostView: NSView {
  /// Where the side card is: past the window's edge (hidden, or parked: the kept cheat sheet), sliding in, at rest on
  /// screen, sliding out.
  enum Phase: Equatable { case hidden, entering, shown, leaving }
  /// Where the card rests when open (window coordinates, top-left), as the root gives it.
  struct Place: Equatable { var card: CGRect }
  /// What the card was last laid out for (tests read `given.place?.card`).
  struct Given: Equatable { var place: Place? }

  private(set) var phase: Phase = .hidden
  private(set) var given = Given()
  /// Told when the card starts sliding out and once it has gone (`AppState.sideCardSliding`).
  weak var app: AppState?
  /// After a slide ends (`shown`: landed, else gone), outside layout: the root shows what's drawn round it, or hides
  /// what slid out.
  var onFinish: ((_ shown: Bool) -> Void)?
  /// The card's levitation shadow, under it: shown only while it rests (faded in as it lands).
  let shadowView = CardShadow()
  /// `rightPanel.sideCard`: the card where it rests, while it's on screen or sliding (E2E only).
  private let probe = Probe()
  /// The last slide started: a later one, or showing at once, makes its end a no-op.
  private var generation = 0
  private var windowWidth: CGFloat = 0
  static let keyPath = "sublayerTransform.translation.x"
  /// How long the shadow takes to come in as the card lands (0.1–0.15 s), in designed seconds.
  static let shadowFadeIn: Double = 0.12

  final class Probe: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
  }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    shadowView.alphaValue = 0
    addSubview(shadowView)
    addSubview(probe)
    probe.isHidden = true
    ViewAnchors.tag(probe, "rightPanel.sideCard")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// Adds the card's views (the root's), over the shadow, under the probe.
  func host(_ views: [NSView]) {
    for view in views { addSubview(view, positioned: .below, relativeTo: probe) }
  }

  /// The card's views ask the root for a layout (`superview?.needsLayout`): it lays them out, so it hears it.
  override var needsLayout: Bool {
    get { super.needsLayout }
    set {
      super.needsLayout = newValue
      if newValue { superview?.needsLayout = true }
    }
  }

  /// At rest on screen: what's drawn round it in the root shows.
  var landed: Bool { phase == .shown }
  /// On screen or sliding in.
  var onScreen: Bool { phase == .entering || phase == .shown }

  /// The card's translation (0 at rest; past the window's edge hidden). The model value, as every view of the app reads
  /// its end at once: the window server shows the slide (the main card's frames read the same way, so the gutter
  /// between their views holds at every run-loop activity).
  ///
  /// A ⌘→ pressed again while it slides (an open calling off a close, or the other way) is the one time the model says
  /// something else: it still holds the end of the slide called off, until the root's next layout takes the new end (an
  /// open's, after its width step) and goes on from where the slide has got to (additive: no jump on screen). Until
  /// that layout this reads where the card is at that press, from the presentation, not where the called-off slide
  /// would have ended.
  var shownTranslation: CGFloat {
    guard let layer else { return 0 }
    let shown = reversalPending ? layer.presentation() ?? layer : layer
    return (shown.value(forKeyPath: Self.keyPath) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
  }

  /// Sliding one way while the app now asks for the other (⌘→ pressed again mid-slide), not yet laid out.
  private var reversalPending: Bool {
    guard phase == .entering || phase == .leaving, let panel = app?.rightPanel else { return false }
    let asked = panel.isShowingOrOpening && !panel.showHover
    return asked != (phase == .entering)
  }

  /// Clicks and hover reach the card only while it's on screen (not sliding out or past the edge), and only on it.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard onScreen, let rest = given.place?.card, rest.contains(convert(point, from: superview)) else { return nil }
    return super.hitTest(point)
  }

  /// How far the card goes: from where it rests to just past the window's right edge.
  private var away: CGFloat { max(0, windowWidth - (given.place?.card.minX ?? windowWidth)) }

  /// Where the card rests when open (nil: the panel can't open), in a window `windowWidth` wide. Past the edge (hidden,
  /// a window or panel resized), it's kept just past it. From the root's layout pass: stored state only.
  func place(_ rest: CGRect?, windowWidth: CGFloat) {
    given = Given(place: rest.map { Place(card: $0) })
    self.windowWidth = windowWidth
    shadowView.frame = bounds
    if let rest { probe.frame = rest }
    if phase == .hidden { set(away, animation: nil) }
  }

  /// Behind a Peek, its blur and dim over the card (`SideCardHostContent`'s `PeekBlurView`): here, so it
  /// slides with the card (in the root's modal layer it stayed where the card rests while the card slid in and out). As the
  /// modal layer's (`PeekBlur`), it comes and goes with the Peek and shrinks onto the cut-back card as it opens.
  private var peekBlur: PeekBlur?

  /// The Peek's blur over the card where it rests (`card`, shrunk by `ShellGeometry.peekShrunk`), or none. From the
  /// root's layout pass.
  func showPeekBlur(_ card: CGRect?, cornerRadius: CGFloat) {
    guard let card else {
      peekBlur?.removeFromSuperview()
      peekBlur = nil
      return
    }
    if peekBlur == nil {
      let blur = PeekBlur(cornerRadius: cornerRadius)
      addSubview(blur, positioned: .below, relativeTo: probe)
      peekBlur = blur
    }
    peekBlur?.place(ShellGeometry.peekShrunk(card))
  }

  /// The card's shadow where it rests, cut out by the main card beside it (it never falls on it); `animation` moves it
  /// with the card (a Peek's spring, a divider drag).
  func showShadow(_ side: CardShadow.Card?, main: CardShadow.Card, animation: Animation?) {
    shadowView.show(side.map { [$0] } ?? [], cutouts: [main], animation: animation)
  }

  /// Shows the card (sliding in from past the window's right edge beside the main card) or hides it (sliding out the same
  /// way) when the change is animated; else at once. `mainMove`: how far the main card's right edge moves in this change
  /// (its model's new minus old): the slide covers the same distance on the same curve. With Reduce Motion the change
  /// comes with no `motion` and a `fade` (`Motion.sidebarChange`): it fades in or out where it rests instead
  /// (`crossfade`). From the root's layout pass, or its held hide (`RootView.heldHide`).
  func update(shown: Bool, motion: Animation?, mainMove: CGFloat, fade: Animation? = nil) {
    if shown, isHidden { isHidden = false }
    guard shown != onScreen else {
      if phase == .hidden {
        set(away, animation: nil)
        isHidden = true
      }
      return
    }
    generation &+= 1
    if let fade, AnimationPolicy.app.enabled, given.place != nil { return crossfade(shown: shown, fade: fade) }
    // The shell's motion as the main card gets it (already at the app's length: never through the policy again, which
    // played the slide faster than the main card's edge on a close).
    guard let motion, AnimationPolicy.app.enabled, given.place != nil else { return finish(shown: shown, slid: false) }
    let wasMoving = phase == .entering || phase == .leaving
    phase = shown ? .entering : .leaving
    // Its page is kept while it slides out (stored on the app, read by its next pane refresh; nothing observed).
    app?.sideCardSliding(out: !shown)
    showShadow(false)
    if shown, !wasMoving {
      // From where the main card's edge starts, plus the gutter: as far from its rest as the edge moves (past the window's
      // edge at most, where a hidden card is kept).
      set(-mainMove > 0.5 ? -mainMove : away, animation: nil)
    }
    // Closing, it goes as far as the edge moves, and past the window's edge at least; a reversal goes on from where its
    // motion has got to (additive: the two sum, as the main card's do).
    let target = shown ? 0 : max(mainMove, away)
    let generation = self.generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == generation, self.phase == (shown ? .entering : .leaving) else { return }
        self.finish(shown: shown, slid: true)
      }
    }
    set(target, animation: motion)
    CATransaction.commit()
  }

  /// Reduce Motion (design rule M7): no slide. The card fades in or out where it rests, in the slide's phases (entering,
  /// leaving: no clicks while it goes, its page kept), and `finish` ends it as it ends a slide. Turned back midway, it
  /// fades back from where it is; a slide under way stops at the rest where the fade takes over.
  private func crossfade(shown: Bool, fade: Animation) {
    guard let layer else { return finish(shown: shown, slid: false) }
    let wasMoving = phase == .entering || phase == .leaving
    phase = shown ? .entering : .leaving
    app?.sideCardSliding(out: !shown)
    showShadow(false)
    set(0, animation: nil)
    if shown, !wasMoving { LayerMotion.set(layer, "opacity", to: 0, animation: nil) }
    let generation = self.generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == generation, self.phase == (shown ? .entering : .leaving) else { return }
        self.finish(shown: shown, slid: true)
      }
    }
    LayerMotion.set(layer, "opacity", to: shown ? 1 : 0, animation: fade)
    CATransaction.commit()
  }

  /// Out of the window: a slide under way ends where it was going.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard window == nil, phase == .entering || phase == .leaving else { return }
    generation &+= 1
    finish(shown: phase == .entering, slid: true)
  }

  private func finish(shown: Bool, slid: Bool) {
    let landing = shown && phase == .entering
    set(shown ? 0 : away, animation: nil)
    // Whole again after a fade (`crossfade`), or one cut short.
    if let layer { LayerMotion.set(layer, "opacity", to: 1, animation: nil) }
    phase = shown ? .shown : .hidden
    isHidden = !shown
    probe.isHidden = !shown
    showShadow(shown, fading: landing)
    // Gone past the edge: its page is let go on the next turn (not from inside a layout or a commit's completion).
    if !shown, app?.sideCardSlidingOut == true {
      Task { @MainActor [weak app] in app?.sideCardSliding(out: false) }
    } else {
      app?.sideCardSliding(out: false)
    }
    if slid { onFinish?(shown) }
  }

  /// The shadow shows while the card rests, fading in as it lands (`shadowFadeIn`): a layer opacity on the render
  /// server, nothing drawn again.
  private func showShadow(_ shown: Bool, fading: Bool = false) {
    guard let layer = shadowView.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.removeAnimation(forKey: "fade")
    shadowView.alphaValue = shown ? 1 : 0
    if shown, fading, AnimationPolicy.app.enabled {
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 0
      fade.toValue = 1
      fade.duration = Motion.duration(Self.shadowFadeIn)
      fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(fade, forKey: "fade")
    }
    CATransaction.commit()
  }

  private func set(_ x: CGFloat, animation: Animation?) {
    guard let layer else { return }
    // There while it's on screen or sliding (E2E reads where it rests).
    probe.isHidden = phase == .hidden
    LayerMotion.set(layer, Self.keyPath, to: x, animation: animation)
    if animation == nil { LayerMotion.stop(layer, Self.keyPath) }
  }
}
