import AppKit
import DewCore

/// The toast stack at the bottom center (in Core Animation): 350 pt cards, oldest first, the newest on top; at rest
/// each older card peeks above the next, scaled down 5 % a step from its top edge and faded the same, gone past the
/// third; hovered, they fan out 10 pt apart (`ToastStackLayout`, shared). The stack comes up from below the window on a
/// 0.55-damped spring; later cards slide up inside the stack's clip with a fade (0.8-damped; 0.55 for the only one);
/// hover fans out on a 0.5 s 0.55-damped interactive spring. "Clear all" shows above the cards after a short hover.
/// Only the cards and Clear all take clicks.
///
/// A card: the icon (16 pt semibold rounded, in a 30 pt column), the title (body semibold), ✕; then the text, the
/// struck text, the key caps, the action pills and the progress bar, 30 pt in; 15 pt above and below, 18 at the sides;
/// on the frame's glass with the page rows' emboss, or the frame color with a 0.5 pt hairline.
///
/// On a solid frame the stack casts three shadows after its clip (black 5 % r20, 6 % r10, 18 % r2, each over the last),
/// so the clip doesn't cut them; glass cards cast their own. On glass an older card at rest shows only its strip above
/// the next one (the peek mask), and Clear all is glass too.
///
/// Nothing costly at rest: while cards move the shadows are cast from what's drawn (an offscreen pass
/// each); once every motion has ended they're cast from `shadowPath`s, the cards' and Clear all's shapes split by how
/// opaque the stack is there (`rest`), and with no toasts the shadow views are hidden.
@MainActor
final class Toasts: NSView {
  private let app: AppState
  private let clip = FlippedView()
  /// `ToastStack`'s shadows, outside the clip: each wraps the one before (r20 innermost), as `.shadow` after `.shadow`.
  private let shadows = [FlippedView(), FlippedView(), FlippedView()]
  private static let shadowSpecs: [(opacity: Float, radius: CGFloat)] = [(0.05, 20), (0.06, 10), (0.18, 2)]
  /// At rest, per shadow view: a layer for each part of the stack drawn less than fully opaque (an older card's strip,
  /// 95 % or 90 %), casting that shadow at that part's opacity; hidden while things move and with none such.
  private var partShadows: [[CALayer]] = [[], [], []]
  /// When the last motion started ends (media time): the shadows go onto paths then.
  private var restAt: CFTimeInterval = 0
  private var restWork: DispatchWorkItem?
  private let clearAll = ClearAllButton()
  private var cards: [String: Card] = [:]
  private var order: [String] = []
  private var observation: StateObservation?
  private var shownStack = false
  /// Cards that went down with the stack (`update`), until its motion ends: gone at once if it comes back up first.
  private var leavingWithStack: [Card] = []
  /// The stack going down after its last card (`update`): its clip's frame stays where it rested while its layer slides
  /// (`LayerMotion.slide`, `keys`), and goes to `to` when the slide ends (`work`). The stack coming back first hands the
  /// slide back as the frame motion it was (`LayerMotion.handBack`), and comes up from where it's drawn.
  private var slidingOut: (to: CGRect, keys: [String], work: DispatchWorkItem)?
  private var lastHovered = false
  private var lastCount = 0
  private var tracking: NSTrackingArea?
  /// What it shows, stored by its observation: `update`, the cards and Clear all read only these.
  private var toasts: [Toast] = []
  private var hovered = false
  private var showsClearAll = false
  private var colors = PaletteColors()
  private var shown = false
  /// The stack's pointer showed the hand last (`pointsAtButton` said so for its region). No cursor update comes when the
  /// stack stops owning the hit under the pointer (a card leaves or the stack goes down under a still pointer, the pointer
  /// moves through the clip's margin onto what's under it, or leaves the clip), so the stack puts the cursor back itself
  /// then (`checkHand`, `releaseHand`).
  private var showsHand = false
  private var handRelease: HandRelease?
  /// The main window's stack keeps clear of a chat's composer (`ToastPlacement`): it moves up the usual gap above any
  /// it would cover, and centers on the Agents hub's composer's column; a mini-window's stays at its card's bottom.
  private(set) var keepsClearOfComposers = false
  /// The areas it keeps clear of now (`AppState.toastAvoids`, stored by its observation).
  private var areas: [ToastPlacement.Area] = []

  static let width: CGFloat = 350
  /// The accessibility id of every element in the stack (each card's icon, texts, ✕ and pills, and Clear all): the id
  /// sits on a container that isn't an element itself, so each element inside carries it, over their own ids
  /// (`toast.action`, `toast.dismiss.<id>`, the symbol's name). The stack view here isn't an element either: on it
  /// alone the id was in no tree, and an assistive app (VoiceOver, a timing tool reading the tree) found no
  /// `content.toastStack` while a toast showed. The E2E
  /// frames keep their own names.
  static let accessibilityID = "content.toastStack"
  static let clipMargin: CGFloat = 20
  /// Floats the stack clear of the page card's bottom edge (`ToastStack.bottomMargin`: `APP_MARGIN` + 18 pt).
  static let bottomMargin: CGFloat = ToastStackLayout.margin + 18
  static let glassShadowRoom: CGFloat = 8

  /// Shown while this window looks key (the main window's: it's key; a mini-window's: `MiniWindowState.looksKey`, fading
  /// over 0.2 s).
  private let isShown: () -> Bool
  private let fades: Bool

  convenience init(app: AppState) {
    // RootView's `.opacity(isKeyWindow ? 1 : 0)` under `animationWrapper(.easeInOut(duration: 0.2), value: isKeyWindow)`.
    self.init(app: app, isShown: { [weak app] in app?.isKeyWindow ?? false }, fades: true)
    keepsClearOfComposers = true
    take()
  }

  init(app: AppState, isShown: @escaping () -> Bool, fades: Bool) {
    self.app = app
    self.isShown = isShown
    self.fades = fades
    super.init(frame: .zero)
    wantsLayer = true
    clip.wantsLayer = true
    clip.layer?.masksToBounds = true
    var outer: NSView = self
    for (view, spec) in zip(shadows, Self.shadowSpecs).reversed() {
      view.wantsLayer = true
      view.layer?.shadowColor = NSColor.black.cgColor
      view.layer?.shadowOffset = .zero
      view.layer?.shadowRadius = spec.radius
      view.layer?.actions = ["shadowOpacity": NSNull(), "shadowPath": NSNull(), "bounds": NSNull(), "position": NSNull()]
      outer.addSubview(view)
      outer = view
    }
    outer.addSubview(clip)
    clearAll.alphaValue = 0
    clearAll.action = { [weak app] in app?.toasts.clearAll() }
    clearAll.grew = { [weak self] duration in self?.holdShadows(for: duration) }
    clip.addSubview(clearAll)
    setAccessibilityIdentifier(Self.accessibilityID)
    Pointer.region(clip) { [weak self] point in
      guard let self else { return false }
      let hand = self.pointsAtButton(self.convert(point, from: self.clip))
      self.showsHand = hand
      return hand
    }
    handRelease = HandRelease(on: clip, moved: { [weak self] in self?.checkHand() }, exited: { [weak self] in self?.releaseHand() })
    clearAll.enabledChanged = { [weak self] in self?.checkHand() }
    take()
    if toasts.isEmpty {
      shadows.last?.isHidden = true
      isHidden = true
    }
    observation = StateObservation(value: { [weak self] in self?.reads() ?? Reads() }, changed: { [weak self] _ in
      guard let self else { return }
      self.take()
      if !self.toasts.isEmpty || self.shownStack {
        self.isHidden = false
        self.onVisibilityChanged?(true)
      }
      if let asksForLayout = self.asksForLayout {
        self.pendingUpdate = true
        asksForLayout()
      } else {
        self.update(animated: true)
      }
    })
    // A Text size change: every card shown again at the new size and the stack placed for their heights, at once.
    DewType.observe(self) { [weak self] in
      guard let self, !self.toasts.isEmpty else { return }
      self.update(animated: false)
    }
  }

  /// Told when the toast stack transitions between idle-hidden (no toasts) and visible.
  var onVisibilityChanged: ((Bool) -> Void)?

  /// Who lays a change out: nil, the stack at once, from its observation (a mini-window's); set, the view that lays the
  /// stack out is asked for a layout and calls `layOutPending` from it: the main window's toast layer
  /// (`ToastHostingView`), or the root with `AppState.toastsInRoot` (`DEW_TOASTS_IN_ROOT=1`: laid out with the shell).
  var asksForLayout: (() -> Void)?
  private var pendingUpdate = false

  /// A change taken since the last layout: shown now, moving as it would have from its observation. Only stored state
  /// (`take` stored it), so it runs in a layout pass.
  func layOutPending() {
    guard pendingUpdate else { return }
    pendingUpdate = false
    update(animated: true)
  }

  /// Where the stack takes clicks: each card's frame (scaled from its top edge, as drawn) and Clear all's while it
  /// shows, in `view`'s coordinates, where they come to rest (the toast layer's `HitArea`; the stack's own hit test
  /// follows the drawing, `drawnPoint`).
  func hitRects(in view: NSView) -> [CGRect] {
    var rects: [CGRect] = []
    for toast in toasts {
      guard let card = cards[toast.id] else { continue }
      let s = card.scale
      let scaled = CGRect(x: card.frame.minX + card.frame.width * (1 - s) / 2, y: card.frame.minY,
                          width: card.frame.width * s, height: card.frame.height * s)
      rects.append(clip.convert(scaled, to: view))
    }
    if showsClearAll { rects.append(clip.convert(clearAll.frame, to: view)) }
    return rects
  }

  /// Everything a card, the stack or Clear all shows, compared as a whole: a write of the same values (a toast set again
  /// as it was) lays nothing out.
  private func reads() -> Reads {
    var reads = Reads()
    for toast in app.toasts.visibleToasts {
      reads.add(toast.id)
      reads.add(toast.title)
      reads.add(toast.text)
      reads.add(toast.struckText)
      reads.add(toast.icon)
      reads.add(toast.iconColorRole)
      reads.add(toast.showsDismissButton)
      reads.add(toast.action?.title)
      reads.add(toast.action?.shortcutHint)
      reads.add(toast.action?.plain)
      reads.add(toast.secondaryAction?.title)
      reads.add(toast.moreActions.map(\.title))
      reads.add(toast.progress)
      reads.add(toast.keys)
      reads.add(toast.keysLabel)
    }
    reads.add(app.toasts.isHovered)
    reads.add(app.toasts.showsClearAll)
    reads.add(PaletteColors(app.palette))
    reads.add(isShown())
    if keepsClearOfComposers { reads.add(ToastPlacement.regions(Array(app.toastAvoids.values))) }
    return reads
  }

  private func take() {
    toasts = app.toasts.visibleToasts
    hovered = app.toasts.isHovered
    showsClearAll = app.toasts.showsClearAll
    colors = PaletteColors(app.palette)
    shown = isShown()
    areas = keepsClearOfComposers ? ToastPlacement.regions(Array(app.toastAvoids.values)) : []
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The cards' and Clear all's colors resolve in the window's appearance, which a color-scheme switch changes after
  /// the palette (the observation restyles them in the old one): restyle in the new one, at once.
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    guard !toasts.isEmpty || shownStack else { return }
    update(animated: false)
  }

  /// Only the cards and Clear all take the pointer, where they're drawn now (`drawnPoint`), newer cards over older: a
  /// card's depth scale shrinks its click targets with it (the shoulders beside an older card reach the page, and its ✕
  /// and pills take clicks where they're drawn), mid-motion too. AppKit's own walk
  /// would test the views' frames, which know nothing of the scale.
  override func hitTest(_ point: NSPoint) -> NSView? {
    drawnHit(superview.map { convert(point, from: $0) } ?? point)
  }

  /// The pointing hand where a click goes to a button as drawn now (`drawnHit`): an older card's scaled ✕ and pills,
  /// and Undo or Clear all mid-motion, following the scale. One region on the clip, set as the
  /// pointer enters and moves (`Pointer.region`), and again once a motion ends (`rest`) for a still pointer: nothing
  /// per frame. The buttons carry no pointer of their own: theirs followed their unscaled frames.
  private func pointsAtButton(_ local: CGPoint) -> Bool {
    var view = drawnHit(local)
    while let current = view, current !== clip {
      if current is PillButton || current is ClearAllButton { return true }
      view = current.superview
    }
    return false
  }

  /// `hitTest`'s walk, from a point in the stack's coordinates.
  private func drawnHit(_ local: CGPoint) -> NSView? {
    guard shown else { return nil }
    // The clip shows only what's inside it, where it's drawn (it comes up with the stack).
    guard clip.bounds.contains(drawnPoint(local, in: clip)) else { return nil }
    for view in clip.subviews.reversed() {
      if let card = view as? Card {
        if let hit = card.hit(local, in: self) { return hit }
      } else if view === clearAll, clearAll.isEnabled {
        // Clear all's own hit test takes its superview's (the clip's) points.
        if let hit = clearAll.hitTest(clip.convert(drawnPoint(local, in: clearAll), from: clearAll)) { return hit }
      }
    }
    return nil
  }

  /// `point` (in the stack's coordinates) on `view` as it's drawn now, in `view`'s coordinates: through the layers'
  /// presentation values, so a card's depth scale (its layer's `sublayerTransform`, which NSView geometry doesn't know)
  /// counts, and so do the slides, fan-out and scale while they move. The stack itself doesn't move (only fades).
  fileprivate func drawnPoint(_ point: CGPoint, in view: NSView) -> CGPoint {
    guard let from = layer, let to = view.layer else { return view.convert(point, from: self) }
    // Both from the presentation tree, or (not yet committed) both from the model's, which has the scale at rest.
    var source = from, target = to
    if let a = from.presentation(), let b = to.presentation() { source = a; target = b }
    let p = target.convert(Self.layerPoint(point, of: self, layer: from), from: source)
    return Self.layerPoint(p, of: view, layer: to)
  }

  /// A view's point in its layer's coordinates, or back (the same flip): a flipped view's layer may still be bottom-up
  /// (`restingParts`).
  private static func layerPoint(_ point: CGPoint, of view: NSView, layer: CALayer) -> CGPoint {
    view.isFlipped == layer.contentsAreFlipped() ? point : CGPoint(x: point.x, y: layer.bounds.minY + layer.bounds.maxY - point.y)
  }

  /// The window's size: the stack stays at its bottom center (a resize moves it at once).
  func place(size: CGSize, origin: CGPoint = .zero) {
    guard frame.size != size || frame.origin != origin else { return }
    let resized = frame.size != size
    frame = CGRect(origin: origin, size: size)
    if resized { update(animated: false) }
  }

  /// Over the Agents hub's composer: its column's middle (nil elsewhere: the window's).
  private var centerX: CGFloat? { ToastPlacement.centerX(in: bounds.size, areas: areas, width: Self.width) }

  private func update(animated: Bool) {
    let glass = colors.glassFrame
    let appearance = effectiveAppearance
    if fades {
      let was = layer!.opacity
      LayerMotion.set(layer!, "opacity", to: shown ? 1 : 0, animation: animated ? AnimationPolicy.app(.easeInOut(duration: 0.2)) : nil)
      // Faded in or out, never hidden: a mini-window counts its glass by it (`MaxGlassPresence`).
      if layer!.opacity != was { MaxGlassPresence.noteFade(in: window) }
    } else {
      alphaValue = shown ? 1 : 0
    }
    // The cards: made for new toasts, refreshed for the rest.
    var inserted: [String] = []
    for toast in toasts {
      let card = cards[toast.id] ?? {
        let card = Card(app: app)
        clip.addSubview(card)
        cards[toast.id] = card
        inserted.append(toast.id)
        return card
      }()
      card.show(toast, colors: colors, appearance: appearance, overFrostedPicture: centerX != nil)
    }
    let ids = toasts.map(\.id)
    let removed = order.filter { !ids.contains($0) }
    order = ids
    // The clip: the stack and 20 pt above and beside it, and the glass cards' shadow room below.
    let width = Self.width
    let heights = toasts.map { cards[$0.id]?.height(width: width) ?? 0 }
    let frames = Self.depthFrames(heights: heights, hovered: hovered)
    let clearRow: CGFloat = clearAll.fittingSize.height
    let stackHeight = clearRow + 5 + frames.height
    let room = glass ? Self.glassShadowRoom : 0
    // Up so its cards cover no composer, centered on the hub's (`ToastStackView.lift`, `centerX`).
    let center = centerX
    let lift = areas.isEmpty ? 0 : ToastPlacement.lift(in: bounds.size, cardsHeight: stackHeight, avoiding: areas.map(\.frame),
                                                       width: width, margin: Self.bottomMargin, centerX: center)
    let clipFrame = CGRect(x: ((center ?? bounds.width / 2) - width / 2).rounded() - Self.clipMargin,
                           y: bounds.height - Self.bottomMargin - lift - stackHeight - Self.clipMargin,
                           width: width + 2 * Self.clipMargin, height: stackHeight + Self.clipMargin + room)
    let countSpring = AnimationPolicy.app(.spring(response: 0.5, dampingFraction: toasts.count <= 1 ? 0.55 : 0.8))
    let hoverSpring = AnimationPolicy.app(.interactiveSpring(response: 0.5, dampingFraction: 0.55))
    // The hover's spring takes it, else the count's; neither (a toast swapped in at the visible limit, a progress tick)
    // moves at once.
    let hoverChanged = hovered != lastHovered
    let motion: Animation? = !animated ? nil : hoverChanged ? hoverSpring : toasts.count != lastCount ? countSpring : nil
    lastHovered = hovered
    lastCount = toasts.count
    // How long what this update starts moves: the shadows are cast from what's drawn until then.
    var moves = motion?.duration ?? 0
    // The stack comes up from below the window when the first card arrives, and goes back down after the last.
    let stackShown = !toasts.isEmpty
    if stackShown { shadows.last?.isHidden = false }
    // The cards that come or go with the stack itself ride it (its move from the bottom): a card slides and fades on
    // its own only when it joins or leaves a stack already on screen, never when it comes or goes with the stack.
    // Sliding and fading the first card inside the clip as the clip came up on the same 0.55-damped spring was twice
    // the travel, so it still moved ~0.2 s after the reference (ui/focus mode's F presses).
    let stackMoves = stackShown != shownStack
    // When the stack's own motion ends (a card leaving with it goes then).
    var stackMotionEnds: TimeInterval = 0
    if stackMoves {
      shownStack = stackShown
      // The stack moves by its own height, and its Clear all row has none while Clear all is hidden. The clip keeps
      // that row (`clearRow`), so it travels that much less: the cards start (and end) just below the window, and the
      // 0.55 spring's swings are the reference's size. With the whole row it went ~20 % further, and its last swing
      // still moved the cards ~0.2 s after the shell had stopped (ui/focus mode's F presses). Leaving, only if
      // Clear all was already out of sight.
      let rowHidden = !showsClearAll && (stackShown || clearAll.layer?.opacity == 0)
      var below = clipFrame.offsetBy(dx: 0, dy: bounds.height - clipFrame.minY - (rowHidden ? clearRow : 0))
      if inToastLayer {
        // The main window's layer: the top of what it draws (the first card, or Clear all while it shows) ends
        // `clipMargin` below the window, at least 90 pt. By the stack's own height the card started 25 pt below, 5 pt
        // further (the toast entrance E2E: 117.9 pt against the reference's 113). Leaving, from the clip as it last
        // rested with its cards, keeping its height: the empty stack's clip took the last card ~64 pt below the window.
        let from = stackShown ? clipFrame : clip.frame
        let drawnTop = from.minY + Self.clipMargin + (rowHidden ? clearRow + 5 : 0)
        below = from.offsetBy(dx: 0, dy: max(90, bounds.height - drawnTop + Self.clipMargin))
      }
      let enter = AnimationPolicy.app(.spring(response: 0.5, dampingFraction: 0.55))
      if animated, let enter { moves = max(moves, enter.duration); stackMotionEnds = enter.duration }
#if DEW_E2E
      if animated, enter != nil {
        e2eStackSlide = stackShown ? (below.minY - clipFrame.minY, 0) : (0, below.minY - clip.frame.minY)
      }
#endif
      if stackShown {
        // Back during the last one's slide-out: the hover from where the pointer is now (no pointer event comes for a
        // still pointer). After this layout pass, which the hover would ask for again.
        if inToastLayer, !leavingWithStack.isEmpty {
          DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.hover(at: window.mouseLocationOutsideOfEventStream)
          }
        }
        for card in leavingWithStack { card.removeFromSuperview() }
        leavingWithStack = []
        // Mid-way down: the slide goes on as the frame's motion to its end, and the way up adds on top, so the stack
        // turns from where it's drawn.
        if let sliding = slidingOut {
          slidingOut = nil
          sliding.work.cancel()
          LayerMotion.handBack(clip, slide: sliding.keys, to: sliding.to)
        }
        clip.frame = below
        LayerMotion.set(clip, frame: clipFrame, animation: animated ? enter : nil)
        // E2E (`motion-length/toast*`): its slide-in per frame, only while a spec listens.
#if DEW_E2E
        if animated, enter != nil { ToastSlideProbe.follow(clip, from: below.minY, to: clipFrame.minY, for: stackMotionEnds + 0.2) }
#endif
      } else {
        // Its frame stays in the window while it slides out of it: moved there at once, the cards' words were no longer
        // drawn on the way down, only their icons and key caps (`LayerMotion.slide`).
        endSlideOut()
        if let keys = LayerMotion.slide(clip, toward: below, animation: animated ? enter : nil) {
          let work = DispatchWorkItem { [weak self] in self?.endSlideOut() }
          slidingOut = (below, keys, work)
          DispatchQueue.main.asyncAfter(deadline: .now() + stackMotionEnds, execute: work)
        } else {
          LayerMotion.set(clip, frame: below, animation: nil)
        }
      }
    } else if stackShown {
      LayerMotion.set(clip, frame: clipFrame, animation: motion)
    }
    // Clear all, right-aligned on its row.
    let ca = clearAll.fittingSize
    clearAll.frame = CGRect(x: Self.clipMargin + width - ca.width, y: Self.clipMargin, width: ca.width, height: ca.height)
    let clearAllFade = !animated ? nil : hoverChanged ? hoverSpring : AnimationPolicy.app(.easeInOut(duration: 0.1))
    if let clearAllFade, clearAll.layer?.opacity != Float(showsClearAll ? 1 : 0) { moves = max(moves, clearAllFade.duration) }
    LayerMotion.set(clearAll.layer!, "opacity", to: showsClearAll ? 1 : 0, animation: clearAllFade)
    clearAll.isEnabled = showsClearAll
    clearAll.restyle(palette: colors, appearance: appearance)
    for (view, spec) in zip(shadows, Self.shadowSpecs) {
      view.frame = CGRect(origin: .zero, size: bounds.size)
      view.layer?.shadowOpacity = glass ? 0 : spec.opacity
    }
    // Each card at its depth.
    let top = Self.clipMargin + clearRow + 5
    for (index, toast) in toasts.enumerated() {
      guard let card = cards[toast.id] else { continue }
      let position = ToastStackLayout.position(index: index, count: toasts.count)
      let scale = ToastStackLayout.scale(position: position, hovered: hovered)
      let opacity = ToastStackLayout.opacity(position: position, hovered: hovered)
      let target = CGRect(x: Self.clipMargin, y: top + frames.tops[index], width: width, height: heights[index])
      // `ToastPeekMask`: on glass an older card at rest shows only its strip above the next one (the rest would show
      // through it), revealed whole while the stack is hovered.
      card.setPeek(ToastStackLayout.peekAmount(position: position) + Metrics.tabRowCornerRadius, height: heights[index],
                   revealed: !(glass && position > 0 && !hovered), animation: inserted.contains(toast.id) ? nil : motion)
      if inserted.contains(toast.id), stackMoves {
        // Arriving with the stack: at its place and look, as the clip brings it up.
        LayerMotion.set(card, frame: target, animation: nil)
        LayerMotion.set(card.layer!, "opacity", to: CGFloat(opacity), animation: nil)
        card.setScale(scale, animation: nil)
      } else if inserted.contains(toast.id) {
        // `.move(edge: .bottom).combined(with: .opacity)`, inside the clip.
        card.frame = target.offsetBy(dx: 0, dy: clipFrame.height - target.minY)
        card.layer?.opacity = 0
        card.setScale(scale, animation: nil)
        LayerMotion.set(card, frame: target, animation: motion)
        LayerMotion.set(card.layer!, "opacity", to: CGFloat(opacity), animation: motion)
      } else {
        LayerMotion.set(card, frame: target, animation: motion)
        LayerMotion.set(card.layer!, "opacity", to: CGFloat(opacity), animation: motion)
        card.setScale(scale, animation: motion)
      }
    }
    for id in removed {
      guard let card = cards[id] else { continue }
      cards[id] = nil
      card.leave()
      // Leaving with the stack: it stays as it is and goes down with the clip, then goes.
      let ridesStack = stackMoves && !stackShown
      if ridesStack {
        leavingWithStack.append(card)
      } else {
        // Down out of the clip with its frame left in it, so its words stay drawn as it goes (`LayerMotion.slide`); it is
        // removed when the motion ends.
        let gone = card.frame.offsetBy(dx: 0, dy: clipFrame.height - card.frame.minY)
        if LayerMotion.slide(card, toward: gone, animation: motion) == nil {
          LayerMotion.set(card, frame: gone, animation: nil)
        }
        LayerMotion.set(card.layer!, "opacity", to: 0, animation: motion)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + (ridesStack ? stackMotionEnds : motion?.duration ?? 0)) { [weak self] in
        self?.leavingWithStack.removeAll { $0 === card }
        card.removeFromSuperview()
        self?.checkHand()
      }
    }
    holdShadows(for: moves)
    // A card gone (it takes no clicks as it leaves) or the stack hidden under a still pointer.
    checkHand()
  }

  /// The stack's slide-out (`slidingOut`) ends: the cards that rode it go, then its clip's frame goes where the slide
  /// took it and its motions stop (never a card left in a clip moved out of the stack's bounds).
  private func endSlideOut() {
    guard let (to, _, work) = slidingOut else { return }
    slidingOut = nil
    work.cancel()
    for card in leavingWithStack { card.removeFromSuperview() }
    leavingWithStack = []
    LayerMotion.set(clip, frame: to, animation: nil)
    if let layer = clip.layer {
      LayerMotion.stop(layer, "position")
      LayerMotion.stop(layer, "bounds.size")
    }
  }

  /// The hand stays only while the pointer is on a button of the stack as drawn now, with the stack owning the hit there.
  private func checkHand() {
    guard showsHand else { return }
    if let window, !isHiddenOrHasHiddenAncestor {
      let windowPoint = window.mouseLocationOutsideOfEventStream
      if pointsAtButton(convert(windowPoint, from: nil)), let hit = Self.windowHit(window, at: windowPoint), hit.isDescendant(of: self) {
        return
      }
    }
    releaseHand()
  }

  /// The stack no longer owns the pointer: the arrow, then the cursor of what's under it now (its pointer, `Pointer`,
  /// from the view hit up; its cursor rects), as a cursor update on entering it would have set.
  private func releaseHand() {
    guard showsHand else { return }
    showsHand = false
    NSCursor.arrow.set()
    guard let window else { return }
    guard var view = Self.windowHit(window, at: window.mouseLocationOutsideOfEventStream), !view.isDescendant(of: self) else { return }
    window.invalidateCursorRects(for: view)
    while true {
      Pointer.refresh(view)
      guard let up = view.superview else { break }
      view = up
    }
  }

  /// The view the window hits at `windowPoint` (as AppKit's own event routing finds it).
  private static func windowHit(_ window: NSWindow, at windowPoint: NSPoint) -> NSView? {
    guard let content = window.contentView else { return nil }
    let root = content.superview ?? content
    return root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    super.viewWillMove(toWindow: newWindow)
    if newWindow == nil { showsHand = false }
  }

  /// The clip's moves and exit, for `checkHand` and `releaseHand` (the region's own area sets the cursor only where the
  /// stack owns the hit).
  @MainActor
  private final class HandRelease: NSResponder {
    private let moved: () -> Void
    private let exited: () -> Void

    init(on view: NSView, moved: @escaping () -> Void, exited: @escaping () -> Void) {
      self.moved = moved
      self.exited = exited
      super.init()
      // Pointer action: toast-hover
      view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                          owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // Pointer action: toast-hover
    override func mouseMoved(with event: NSEvent) { moved() }
    // Pointer action: toast-hover
    override func mouseExited(with event: NSEvent) { exited() }
  }

  /// A motion of `duration` starts: until every motion started has ended, the shadows are cast from what's drawn (cards
  /// sliding in below the clip, fading, scaling, exactly as drawn); then `rest`.
  private func holdShadows(for duration: Double) {
    let now = CACurrentMediaTime()
    if duration > 0 {
      setShadowPaths(fromDrawn: true) { _ in [] }
      restAt = max(restAt, now + duration)
    }
    restWork?.cancel()
    restWork = nil
    guard restAt > now else { rest(); return }
    let work = DispatchWorkItem { [weak self] in self?.rest() }
    restWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (restAt - now), execute: work)
  }

  /// At rest. No toasts: the shadow views (and the clip, off the window by now) are hidden, so there's no shadow work.
  /// On a solid frame each shadow is cast from paths, so there's no offscreen pass: the parts of the stack drawn fully
  /// opaque on the view's own layer, each part drawn less so (an older card's strip above the next, at 95 % or 90 %,
  /// over what's behind it) on a layer of its own at that much of the shadow's opacity, as a shadow of the drawn stack
  /// has it. On glass there's none (the cards cast their own).
  ///
  /// Off the drawn stack's shadow by a hair: an outer shadow doesn't shadow the inner ones (under 1 % black), and
  /// where two parts' shadows meet they lay over each other instead of adding (under 1 %, and only within a shadow's
  /// radius of the seam).
  private func rest() {
    restWork = nil
    // A still pointer over what just moved: the hand where a button came to rest under it (or went, when the stack no
    // longer owns the hit there: `checkHand`).
    Pointer.refresh(clip)
    checkHand()
    if toasts.isEmpty {
      for view in shadows { view.layer?.shadowOpacity = 0 }
      setShadowPaths { _ in [] }
      shadows.last?.isHidden = true
      isHidden = true
      onVisibilityChanged?(false)
      app.toasts.resetHoverIfEmpty()
      return
    }
    guard !colors.glassFrame else {
      setShadowPaths { _ in [] }
      return
    }
    setShadowPaths { [self] view in restingParts(in: view) }
  }

  /// Each shadow view's paths: the fully opaque part on its own layer, the rest on its part layers (none: no shadow
  /// work). `fromDrawn` (while something moves): no paths, each shadow cast from what's drawn (an offscreen pass each).
  /// An empty path there cast none: the solid stack slid in with no shadow and its shadows came on as it came to rest,
  /// the last change on screen (still 32–43 ms after the rest had settled, measured).
  private func setShadowPaths(fromDrawn: Bool = false, _ parts: (NSView) -> [(path: CGPath, opacity: CGFloat)]) {
    for (index, view) in shadows.enumerated() {
      guard let layer = view.layer else { continue }
      let all = parts(view)
      let solid = all.first(where: { $0.opacity >= 1 })?.path
      let faint = all.filter { $0.opacity < 1 }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      // At rest with none fully opaque: an empty path, never nil (a nil path draws the shadow from the content,
      // offscreen). Moving: nil, that offscreen pass on purpose.
      let rest: CGPath? = fromDrawn ? nil : solid ?? CGMutablePath()
      if layer.shadowPath != rest { layer.shadowPath = rest }
      while partShadows[index].count < faint.count {
        let part = CALayer()
        part.actions = ["shadowOpacity": NSNull(), "shadowPath": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        part.shadowColor = NSColor.black.cgColor
        part.shadowOffset = .zero
        part.shadowRadius = Self.shadowSpecs[index].radius
        // Under the stack (the view's subviews draw over its layer's sublayers anyway).
        layer.insertSublayer(part, at: 0)
        partShadows[index].append(part)
      }
      for (slot, part) in partShadows[index].enumerated() {
        guard slot < faint.count else {
          part.isHidden = true
          part.shadowPath = nil
          continue
        }
        part.frame = layer.bounds
        part.shadowPath = faint[slot].path
        part.shadowOpacity = layer.shadowOpacity * Float(faint[slot].opacity)
        part.isHidden = false
      }
      CATransaction.commit()
    }
  }

  /// What the clip shows at rest, in `view`'s layer, cut by the clip, split by how opaque it's drawn there: each card still
  /// showing (scaled from its top edge, its corners with it) at its opacity over the cards behind it (newer cards over
  /// older), and Clear all's capsule while it shows. One path per opacity, its parts not overlapping.
  private func restingParts(in view: NSView) -> [(path: CGPath, opacity: CGFloat)] {
    var shapes: [(path: CGPath, opacity: CGFloat)] = []
    let clipRect = clip.convert(clip.bounds, to: view)
    // A flipped view's layer may still be bottom-up: the path goes in the layer's own coordinates.
    let flip = !(view.layer?.contentsAreFlipped() ?? true)
    func inLayer(_ rect: CGRect) -> CGRect {
      let cut = rect.intersection(clipRect)
      guard flip, !cut.isNull else { return cut }
      return CGRect(x: cut.minX, y: view.bounds.height - cut.maxY, width: cut.width, height: cut.height)
    }
    // Front to back: the clip draws its later subviews over the earlier ones.
    let front = clip.subviews.reversed().compactMap { sub in cards.values.first(where: { $0 === sub }) }
    for card in front {
      let opacity = CGFloat(card.layer?.opacity ?? 0)
      guard opacity > 0 else { continue }
      let frame = clip.convert(card.frame, to: view)
      let s = card.scale
      let rect = inLayer(CGRect(x: frame.minX + frame.width * (1 - s) / 2, y: frame.minY, width: frame.width * s, height: frame.height * s))
      guard !rect.isNull, !rect.isEmpty else { continue }
      shapes.append((Shapes.continuous(rect, radius: Metrics.tabRowCornerRadius * s), min(1, opacity)))
    }
    if showsClearAll, (clearAll.layer?.opacity ?? 0) > 0 {
      let frame = clip.convert(clearAll.frame, to: view)
      let s = clearAll.scale
      let rect = inLayer(frame.insetBy(dx: frame.width * (1 - s) / 2, dy: frame.height * (1 - s) / 2))
      if !rect.isNull, !rect.isEmpty {
        shapes.insert((CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil),
                       min(1, CGFloat(clearAll.layer?.opacity ?? 1))), at: 0)
      }
    }
    return Self.parts(frontToBack: shapes)
  }

  /// Shapes drawn front to back, each at its opacity, as the parts that don't overlap: each shape's part no shape in front
  /// of it covers, split by the shapes behind it (seen through it: `1 − (1 − a)(1 − b)`), one path per opacity.
  static func parts(frontToBack shapes: [(path: CGPath, opacity: CGFloat)]) -> [(path: CGPath, opacity: CGFloat)] {
    var pieces: [(path: CGPath, opacity: CGFloat)] = []
    var inFront: CGPath?
    for (index, shape) in shapes.enumerated() {
      let shown = inFront.map { shape.path.subtracting($0) } ?? shape.path
      var split = [(path: shown, opacity: shape.opacity)]
      if shape.opacity < 1 {
        for behind in shapes[(index + 1)...] {
          split = split.flatMap { piece -> [(path: CGPath, opacity: CGFloat)] in
            guard piece.opacity < 1 else { return [piece] }
            return [(piece.path.intersection(behind.path), 1 - (1 - piece.opacity) * (1 - behind.opacity)),
                    (piece.path.subtracting(behind.path), piece.opacity)]
          }
        }
      }
      pieces += split.filter { !$0.path.isEmpty && !$0.path.boundingBoxOfPath.isEmpty }
      inFront = inFront.map { $0.union(shape.path) } ?? shape.path
    }
    // One path per opacity (to a thousandth): the parts don't overlap, so their subpaths fill as their union.
    var byOpacity: [(path: CGMutablePath, opacity: CGFloat)] = []
    for piece in pieces {
      let opacity = (piece.opacity * 1000).rounded() / 1000
      if let slot = byOpacity.firstIndex(where: { $0.opacity == opacity }) {
        byOpacity[slot].path.addPath(piece.path)
      } else {
        let path = CGMutablePath()
        path.addPath(piece.path)
        byOpacity.append((path, opacity))
      }
    }
    return byOpacity.map { ($0.path, $0.opacity) }
  }

  /// `ToastDepthStack.frames`: each card's top and the stack's height; a card's slot is its height plus
  /// `ToastStackLayout.bottomPadding`, never negative.
  static func depthFrames(heights: [CGFloat], hovered: Bool) -> (tops: [CGFloat], height: CGFloat) {
    var tops: [CGFloat] = []
    var y: CGFloat = 0
    for (index, height) in heights.enumerated() {
      tops.append(y)
      y += max(0, height + ToastStackLayout.bottomPadding(index: index, count: heights.count, hovered: hovered, height: height))
    }
    return (tops, y)
  }

  /// The main window's stack, in its toast layer (set by `ToastHostingView`); without it (a mini-window's), the stack
  /// in the root:
  /// - hovered only over the cards and Clear all (the bounds of `hitRects`), not the whole clip with the cards' 20 pt
  ///   margins and Clear all's row (the in-root stack's padded hover area). With the clip, the main window's toast
  ///   stayed up while the pointer rested just above or beside its card, and a pointer leaving the card there never
  ///   ended the hover (measured up ~5.4–7.3 s, where ~3 s was expected);
  /// - it comes up from `clipMargin` below the window, not by its own height (which leaves the cards 25 pt below).
  var inToastLayer = false

#if DEW_E2E
  /// E2E (`toast entrance`): the stack's last slide up or down with it as set, in points below where it rests (positive
  /// down): where it starts and where it ends (a slide-out from rest starts at 0).
  private(set) var e2eStackSlide: (start: CGFloat, end: CGFloat)?
  /// E2E (`toast entrance`): the stack's shadow views, outermost first, each with its part layers.
  var e2eShadows: [(view: NSView, parts: [CALayer])] { Array(zip(shadows, partShadows)) }
#endif

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { clip.removeTrackingArea(tracking) }
    // Pointer action: toast-hover
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    clip.addTrackingArea(area)
    tracking = area
  }

  // Pointer action: toast-hover
  override func mouseEntered(with event: NSEvent) { hover(at: event.locationInWindow) }
  // Pointer action: toast-hover
  override func mouseMoved(with event: NSEvent) { if inToastLayer { hover(at: event.locationInWindow) } }
  // Pointer action: toast-hover
  override func mouseExited(with event: NSEvent) { app.toasts.isHovered = false }

  /// The pointer at `windowPoint` in the clip: the stack is hovered there (only over a card or Clear all with
  /// `inToastLayer`, and only while a toast is up).
  private func hover(at windowPoint: NSPoint) {
    var over = !app.toasts.toasts.isEmpty
    if over, inToastLayer {
      let rects = hitRects(in: self)
      over = shown && rects.reduce(CGRect.null) { $0.union($1) }.contains(convert(windowPoint, from: nil))
    }
    if app.toasts.isHovered != over { app.toasts.isHovered = over }
  }

  final class FlippedView: NSView {
    override var isFlipped: Bool { true }
  }

  /// "Clear all" (`ToastClearAllButton`): 12 pt secondary at 70 % (90 % hovered) in a capsule, 4 pt above and below and 8 at
  /// the sides, the frame color with a 0.5 pt primary 30 % line; 2 % bigger hovered.
  final class ClearAllButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    /// Its hover grow starts, running this long (the stack's shadows follow it).
    var grew: ((Double) -> Void)?
    /// Its `isEnabled` changed (the stack's hand goes if it was on it).
    var enabledChanged: (() -> Void)?
    /// Its hover scale, about its middle.
    private(set) var scale: CGFloat = 1
    /// Shown: it takes clicks and has its e2e frame.
    var isEnabled = false {
      didSet {
        guard isEnabled != oldValue else { return }
        // The stack's pointer (`Toasts.pointsAtButton`, on the clip) reads it.
        superview.map { Pointer.refresh($0) }
        enabledChanged?()
        if isEnabled { ViewAnchors.tag(self, "toastStack.clearAll") } else { ViewAnchors.untag(self) }
      }
    }
    private let label = Label(labelWithString: "Clear all")
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      DewType.track(label, 12)
      addSubview(label)
      setAccessibilityIdentifier(Toasts.accessibilityID)
      setAccessibilityRole(.button)
      // Named by its words, now that its label isn't a child.
      setAccessibilityLabel("Clear all")
      setAccessibilityElement(true)
    }

    /// A button to VoiceOver, named by its words: its label isn't a text of its own.
    override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }

    /// VoiceOver's press clears; not while it isn't shown.
    override func accessibilityPerformPress() -> Bool {
      // Shown and in the tree (a stack faded with its window isn't).
      guard isEnabled, isAccessibilityElement(), let action else { return false }
      action()
      return true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Out of the accessibility tree while it isn't drawn (faded out until the stack's been hovered a moment, or the
    /// whole stack faded with its window).
    override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) && isDrawnUp() }
    override var fittingSize: NSSize {
      let s = label.intrinsicContentSize
      return NSSize(width: s.width - 4 + 16, height: s.height + 8)
    }

    /// On the glass frame: Liquid Glass in the capsule, the frame's color at its glass fill inside it.
    private var glass: GlassView?
    private let glassFill = GlassFillView()

    func restyle(palette: PaletteColors, appearance: NSAppearance) {
      let radius = fittingSize.height / 2
      layer?.cornerRadius = radius
      if palette.glassFrame {
        // `Capsule().fill(background.opacity(frameGlassFillOpacity)).liquidGlass(in: Capsule())`, a 1 pt primary 5 % line.
        let view = glass ?? {
          let view = GlassView()
          glassFill.wantsLayer = true
          view.contentView = glassFill
          addSubview(view, positioned: .below, relativeTo: label)
          glass = view
          return view
        }()
        view.isHidden = false
        view.cornerRadius = radius
        glassFill.layer?.cornerRadius = radius
        glassFill.layer?.backgroundColor = palette.background
          .opacity(palette.frameGlassFillOpacity(dark: ColorMath.isDark(appearance))).cgColor(in: appearance)
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
      } else {
        glass?.isHidden = true
        layer?.backgroundColor = palette.background.cgColor(in: appearance)
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
      }
      glass?.frame = bounds
      label.textColor = NSColor.secondaryLabelColor.opacity(hovering ? 0.9 : 0.7)
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: 8 - 2, y: 4, width: s.width, height: s.height)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) { hovering = true; label.textColor = NSColor.secondaryLabelColor.opacity(0.9); grow() }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) { hovering = false; label.textColor = NSColor.secondaryLabelColor.opacity(0.7); grow() }

    /// `scaleEffect(hovering ? 1.02 : 1)` about its center, on `animationWrapper(.interactiveSpring(), value: hovering)`.
    private func grow() {
      guard let layer else { return }
      let scale: CGFloat = hovering ? 1.02 : 1
      let animation = AnimationPolicy.app(.interactiveSpring())
      if scale != self.scale { self.scale = scale; grew?(animation?.duration ?? 0) }
      LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: PeekSpring.transform(scale: CGSize(width: scale, height: scale), of: layer, size: bounds.size)),
                              animation: animation)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { isEnabled ? super.hitTest(point) : nil }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard isEnabled, bounds.contains(drawnLocation(of: event)) else { return }
      action?()
    }
  }

  /// One toast's card (`ToastCardView`, `ToastCardBackground`).
  final class Card: NSView {
    private let app: AppState
    private var toast: Toast?
    /// Over the Agents hub's composer: the hub chips' white glass (`show`).
    private var overFrostedPicture = false
    private var glass: GlassView?
    private let fill = StillLayer()
    private let hairline = StillShapeLayer()
    private let emboss = Emboss()
    private let content = FlippedView()
    private let icon = StillLayer()
    private let title = Label(labelWithString: "")
    private let text = WrapLabel(wrappingLabelWithString: "")
    private let struck = Label(labelWithString: "")
    private let keysLabel = Label(labelWithString: "")
    private let dismiss = PillButton()
    private let primary = PillButton()
    private let secondary = PillButton()
    /// A row of its own under the actions (`toast.moreActions`: WebKit routing's Try in WebKit / Load in Chromium), each a
    /// secondary pill, 16 pt apart (`toast.moreAction.<i>`).
    private var more: [PillButton] = []
    private let progressTrack = StillLayer()
    private let progressBar = StillLayer()
    private var caps: [CALayer] = []
    /// The key caps under the title, drawn in `show` (from the stored palette colors, not in `layout()`).
    private var capsDrawn: [Keycap.Drawn] = []
    /// Where the key caps' row is (they are layers): its E2E frame, `toast.keys.<id>`.
    private let keysFrame = NSView()
    /// Its depth scale, from its top edge (the stack's resting shadow follows it).
    private(set) var scale: CGFloat = 1
    /// Sliding out after its toast went (`leave`): it takes no clicks and carries no E2E or anchor id.
    private var leaving = false
    /// Sliding out (`leave`): its pills take no press.
    var isLeaving: Bool { leaving }

    /// Its toast went: it slides out (the stack's removal) taking no hits, and its ids go at once, as the leaving card
    /// is no target. Kept, its `toast.action` was found before the stack had laid out the next toast (the toast-layer
    /// test right after the Undo test, 0.5 ms after the page went: "the layer knows where its card is" failed, and the
    /// hover went to the leaving pill's place below the stack, so the stack never paused and the Undo toast ran out
    /// before the click).
    func leave() {
      leaving = true
      for view in [self, dismiss, keysFrame, primary, secondary] as [NSView] + more { ViewAnchors.untag(view) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { leaving ? nil : super.hitTest(point) }

    /// The icon (a layer) to VoiceOver, made once per symbol.
    private var iconElement: (symbol: String, element: NSAccessibilityElement)?

    /// The card to VoiceOver: its icon (an image named as the symbol), the title, the ✕, the text, the struck text, the
    /// keys and the pills, in that order; none while it slides out (a removed view's elements go at once). For Mark as
    /// done's toast: the image, "Marked as done" and Undo, 3 elements.
    override func accessibilityChildren() -> [Any]? {
      guard !leaving, let toast else { return [] }
      let order: [NSView] = [title, dismiss, text, struck, keysLabel, keysFrame, primary, secondary] + more
      var children = AccessibilityFixes.ordered(super.accessibilityChildren() ?? []) { child in
        order.firstIndex { AccessibilityFixes.isIn(child, $0) } ?? order.count
      }
      // (A name that isn't a symbol draws nothing: no icon element.)
      guard !icon.bounds.isEmpty, AccessibilityFixes.isDrawn(content), SymbolImages.spokenName(toast.icon).isSymbol else { return children }
      let reuse = iconElement?.symbol == toast.icon ? iconElement?.element : nil
      // The content fills the card, so the icon's frame is the same in both.
      guard let element = AccessibilityFixes.iconElement(.symbol(toast.icon), parent: self, frame: icon.frame, reuse: reuse) else {
        return children
      }
      element.setAccessibilityIdentifier(Toasts.accessibilityID)
      iconElement = (toast.icon, element)
      children.insert(element, at: 0)
      return children
    }

    /// What a click at `point` (the stack's coordinates) hits on the card as it's drawn now (`Toasts.drawnPoint`, its
    /// depth scale and motion with it): nil off it, or while it leaves.
    func hit(_ point: CGPoint, in stack: Toasts) -> NSView? {
      guard !leaving, !isHidden else { return nil }
      // The content fills the card (`content.frame = bounds`): mapped to the content's layer, under the card's scale.
      return content.hitTest(convert(stack.drawnPoint(point, in: content), from: content))
    }

    init(app: AppState) {
      self.app = app
      super.init(frame: .zero)
      wantsLayer = true
      layerUsesCoreImageFilters = true
      // A card behind the front one fades each of its layers alone (an experiment: a red square under a 50 % white
      // one at opacity 0.5 reads as each layer faded, masked and scaled too), not as one picture: as one, its glass
      // fill and emboss came out lighter.
      layer?.allowsGroupOpacity = false
      content.wantsLayer = true
      addSubview(content)
      content.layer?.addSublayer(icon)
      // Over the glass: the glass is a subview, and a layer added by hand to the content's own layer is drawn under its
      // subviews' layers, so the icon, the key caps and the progress bar sat under the glass, blurred away (a look
      // check showed no green download icon). The emboss's light is at 5.
      icon.zPosition = 1
      for label in [title, struck, keysLabel] { label.maximumNumberOfLines = 1; label.lineBreakMode = .byTruncatingTail }
      struck.lineBreakMode = .byTruncatingMiddle
      text.maximumNumberOfLines = 3
      text.isSelectable = false
      for view in [title, text, struck, keysLabel, dismiss, primary, secondary, keysFrame] as [NSView] { content.addSubview(view) }
      for l in [progressTrack, progressBar] { l.cornerRadius = 1.5; l.zPosition = 1; content.layer?.addSublayer(l) }
      // (A tip's toast hears the ✕ as Got it: `dismissByPerson`.)
      dismiss.action = { [weak self] in if let id = self?.toast?.id { self?.app.toasts.dismissByPerson(id: id) } }
      primary.action = { [weak self] in if let id = self?.toast?.id { self?.app.toasts.performAction(id: id) } }
      secondary.action = { [weak self] in if let id = self?.toast?.id { self?.app.toasts.performSecondaryAction(id: id) } }
      // Every element's accessibility id is the stack's (`Toasts.accessibilityID`); the action pills' E2E frames keep
      // their names (UIToastUndoTests, the Workspaces sheet's Undo).
      for view in [title, text, struck, keysLabel, dismiss, primary, secondary, keysFrame] as [NSView] {
        AccessibilityFixes.setIdentifier(Toasts.accessibilityID, on: view)
      }
      ViewAnchors.tag(primary, "toast.action")
      ViewAnchors.tag(secondary, "toast.secondaryAction")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The peek mask on the card's content (before its scale): the card and `room` around it, cut `peek` below its top
    /// unless revealed.
    private let peekMask = StillShapeLayer()

    func setPeek(_ peek: CGFloat, height: CGFloat, revealed: Bool, animation: Animation?) {
      guard let layer = content.layer else { return }
      if layer.mask !== peekMask { peekMask.fillColor = NSColor.black.cgColor; layer.mask = peekMask }
      let room = 8.0 // ToastStack.glassShadowRoom
      let width = Toasts.width
      let full = height + room
      let shown = max(0, min(full, revealed ? full : peek))
      peekMask.frame = CGRect(x: 0, y: 0, width: width, height: height)
      LayerMotion.set(peekMask, path: CGPath(rect: CGRect(x: -room, y: -room, width: width + 2 * room, height: room + shown), transform: nil),
                          animation: animation)
    }

    /// Scaled from its top edge, about its middle (`scaleEffect(anchor: .top)`, `ToastStackLayout.scale`: 5 % less per
    /// card behind the front one), its glass, mask and all.
    ///
    /// On the card's own layer's `sublayerTransform`, not the content's `transform`: AppKit owns a view layer's
    /// `transform` and set the content's back, so the cards behind the front one were drawn at full width (a look
    /// check: their top edges as wide as the front card's, in every style). The sublayer transform turns
    /// about the layer's anchor point `a`: a point p draws at a + s (p − a) + t, and it should draw at f + s (p − f),
    /// f the top edge's middle, so t = (1 − s)(f − a).
    func setScale(_ scale: CGFloat, animation: Animation?) {
      self.scale = scale
      guard let layer else { return }
      let size = layer.bounds.size
      let a = CGPoint(x: layer.bounds.minX + layer.anchorPoint.x * size.width, y: layer.bounds.minY + layer.anchorPoint.y * size.height)
      // A flipped view's layer may still be bottom-up (`restingParts`): its top edge is where its own coordinates put it.
      let f = CGPoint(x: layer.bounds.midX, y: layer.contentsAreFlipped() ? layer.bounds.minY : layer.bounds.maxY)
      let transform = CATransform3DConcat(CATransform3DMakeScale(scale, scale, 1),
                                          CATransform3DMakeTranslation((1 - scale) * (f.x - a.x), (1 - scale) * (f.y - a.y), 0))
      LayerMotion.replace(layer, "sublayerTransform", to: NSValue(caTransform3D: transform), animation: animation)
    }

    private var inner: CGFloat { Toasts.width - 36 - 30 }

    /// The title row (the icon, the title and the ✕): as tall as the tallest of them, on whole pixels (measured:
    /// the reference row was 23 pt with the 18 pt bold icon; a 22 pt floor put the card's top and its icon 1 px off).
    private var titleRowHeight: CGFloat {
      let scale = window?.backingScaleFactor ?? 2
      // The ✕ counts at its symbol's height (a bare 13 pt semibold `multiply`), not the pill view's fitting size (the
      // key caps toast's row came out taller, its title 1-2 px low).
      let cross = toast?.showsDismissButton == true
        ? SymbolImages.image("multiply", pointSize: 13, weight: .semibold, color: .labelColor, appearance: effectiveAppearance, scale: scale)?.size.height ?? 0
        : 0
      let tallest = max(icon.bounds.height, title.intrinsicContentSize.height, cross)
      return (tallest * scale).rounded(.up) / scale
    }

    /// The key caps' row (`HStack(spacing: 6) { Text; ContentKeyCapRow(size: 20) }`): as tall as its tallest piece, 21 pt
    /// for a letter's cap (a 15 pt rounded letter's 19 pt line and 1 pt above and below), not the caps' 20 (at 20 the
    /// card was 1 pt short, its top, icon and title a pixel low).
    private var keysRowHeight: CGFloat {
      max(20, capsDrawn.map(\.layout.height).max() ?? 0, keysLabel.isHidden ? 0 : keysLabel.intrinsicContentSize.height)
    }

    /// Its height at `width`: its rows and its padding.
    func height(width: CGFloat) -> CGFloat {
      guard let toast else { return 0 }
      var h: CGFloat = 15 + titleRowHeight
      if !toast.text.isEmpty { text.preferredMaxLayoutWidth = inner; h += 5 + ceil(text.intrinsicContentSize.height) }
      if let s = toast.struckText, !s.isEmpty { h += 5 + ceil(struck.intrinsicContentSize.height) }
      if !toast.keys.isEmpty { h += 5 + keysRowHeight }
      if toast.action != nil { h += 5 + ceil(primary.fittingSize.height) }
      if toast.action != nil, !toast.moreActions.isEmpty, let pill = more.first { h += 5 + ceil(pill.fittingSize.height) }
      if toast.progress != nil { h += 5 + 5 + 3 }
      return h + 15
    }

    /// `overFrostedPicture`: over the Agents hub's composer (`toastOverFrostedPicture`), on the glass frame and not
    /// incognito, the hub chips' lighter white step (white 28 % in light, 6 % in dark), so its own blur shows through.
    func show(_ toast: Toast, colors palette: PaletteColors, appearance: NSAppearance, overFrostedPicture: Bool = false) {
      let onGlass = palette.glassFrame
      self.overFrostedPicture = overFrostedPicture
      self.toast = toast
      setAccessibilityIdentifier("toast.\(toast.id)")
      ViewAnchors.tag(self, "toast.\(toast.id)")
      // The per-toast E2E frames: its ✕ and its key caps' row.
      ViewAnchors.untag(dismiss)
      ViewAnchors.tag(dismiss, "toast.dismiss.\(toast.id)")
      ViewAnchors.untag(keysFrame)
      ViewAnchors.tag(keysFrame, "toast.keys.\(toast.id)")
      let scale = window?.backingScaleFactor ?? 2
      let iconColor: NSColor = switch toast.iconColorRole {
      case .success: .success
      case .failure: .alert
      case .accent: palette.accent
      case .accentAlt: palette.accentAlt
      }
      if let symbol = SymbolImages.image(toast.icon, pointSize: 16, weight: .semibold, color: iconColor, appearance: appearance, scale: scale) {
        // Dew Agent's full-color mark, as it is (never cut out of the ink: it came out an orange square).
        if symbol.isPicture {
          icon.mask = nil
          icon.backgroundColor = nil
          symbol.apply(to: icon)
        } else {
          // Its color on the layer, cut to the glyph: a Display P3 accent (mandarin: red 1.066 in extended sRGB) blends
          // unclamped at the glyph's edges.
          icon.contents = nil
          icon.backgroundColor = iconColor.cgColor(in: appearance)
          let cut = icon.mask ?? StillLayer()
          cut.contents = symbol.image
          cut.contentsScale = symbol.scale
          cut.frame = CGRect(origin: .zero, size: symbol.size)
          icon.mask = cut
        }
        icon.bounds = CGRect(origin: .zero, size: symbol.size)
      }
      title.attributedStringValue = NSAttributedString(string: toast.title, attributes: [.font: DewType.font(13, weight: .semibold),
                                                                                         .foregroundColor: NSColor.labelColor])
      text.stringValue = toast.text
      DewType.track(text, 13)
      text.textColor = .secondaryLabelColor
      text.isHidden = toast.text.isEmpty
      if let s = toast.struckText, !s.isEmpty {
        struck.isHidden = false
        struck.attributedStringValue = NSAttributedString(string: s, attributes: [
          .font: DewType.font(12), .strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.tertiaryLabelColor,
        ])
      } else {
        struck.isHidden = true
      }
      keysLabel.isHidden = toast.keysLabel == nil || toast.keys.isEmpty
      keysLabel.stringValue = toast.keysLabel ?? ""
      DewType.track(keysLabel, 13)
      keysLabel.textColor = .secondaryLabelColor
      // `ContentKeyCapRow`: in macOS's order (⌥⌘←). A tip's toast has the Tips cards' keys: Lazy Search's clear glass
      // keys (`HintGlassKey`, 18 pt), in the same order.
      if toast.glassKeys {
        let more = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        capsDrawn = ShortcutModifiers.menuOrdered(toast.keys).compactMap {
          HintGlassKey.drawn($0, height: 18, more: more, appearance: appearance, scale: scale)
        }
        keysFrame.setAccessibilityElement(true)
        keysFrame.setAccessibilityRole(.staticText)
        keysFrame.setAccessibilityLabel(Keycap.spokenKeys(toast.keys))
      } else {
        capsDrawn = toast.keys.isEmpty ? [] : Keycap.row(toast.keys, size: 20, style: .secondary, colors: palette, appearance: appearance, scale: scale)
        keysFrame.setAccessibilityElement(false)
      }
      dismiss.isHidden = !toast.showsDismissButton
      dismiss.style(symbol: "multiply", title: nil, color: NSColor.secondaryLabelColor.opacity(0.9), appearance: appearance)
      if let action = toast.action {
        primary.isHidden = false
        let keys = action.plain ? [] : action.shortcutHint
        primary.style(symbol: action.plain || !keys.isEmpty ? nil : "arrow.right", title: action.title, color: palette.accent, appearance: appearance)
        primary.showKeys(keys, colors: palette, appearance: appearance)
      } else {
        primary.isHidden = true
      }
      if let action = toast.secondaryAction {
        secondary.isHidden = false
        secondary.style(symbol: nil, title: action.title, color: .secondaryLabelColor, appearance: appearance)
        secondary.showKeys([], colors: palette, appearance: appearance)
      } else {
        secondary.isHidden = true
      }
      // Under the action pills only (only a toast with an action has the row).
      let moreActions = toast.action == nil ? [] : toast.moreActions
      while more.count > moreActions.count { more.removeLast().removeFromSuperview() }
      while more.count < moreActions.count {
        let index = more.count
        let pill = PillButton()
        pill.action = { [weak self] in if let id = self?.toast?.id { self?.app.toasts.performMoreAction(id: id, index: index) } }
        pill.setAccessibilityIdentifier(Toasts.accessibilityID)
        ViewAnchors.tag(pill, "toast.moreAction.\(index)")
        content.addSubview(pill)
        more.append(pill)
      }
      for (pill, action) in zip(more, moreActions) {
        pill.style(symbol: nil, title: action.title, color: .secondaryLabelColor, appearance: appearance)
        pill.showKeys([], colors: palette, appearance: appearance)
      }
      progressTrack.isHidden = toast.progress == nil
      progressBar.isHidden = toast.progress == nil
      progressTrack.backgroundColor = palette.background.highlighted(.low).cgColor(in: appearance)
      progressBar.backgroundColor = palette.accent.cgColor(in: appearance)
      // The ground.
      let radius = Metrics.tabRowCornerRadius
      let dark = ColorMath.isDark(appearance)
      if onGlass {
        let view = self.glass ?? {
          let view = GlassView()
          let fillView = GlassFillView()
          fillView.wantsLayer = true
          view.contentView = fillView
          content.addSubview(view, positioned: .below, relativeTo: nil)
          self.glass = view
          return view
        }()
        view.cornerRadius = radius
        // The opacity in the color.
        if overFrostedPicture, !palette.incognito {
          view.contentView?.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.06 : 0.28).cgColor
        } else {
          let fillOpacity = palette.incognito ? InkGlass.glassFillOpacity : Palette.glassFillOpacity(dark: dark)
          view.contentView?.layer?.backgroundColor = palette.background.opacity(fillOpacity).cgColor(in: appearance)
        }
        view.contentView?.alphaValue = 1
        fill.removeFromSuperlayer()
        hairline.removeFromSuperlayer()
        if emboss.shadow.superlayer == nil { content.layer?.insertSublayer(emboss.shadow, at: 0); content.layer?.addSublayer(emboss.light) }
      } else {
        self.glass?.removeFromSuperview()
        self.glass = nil
        emboss.shadow.removeFromSuperlayer()
        emboss.light.removeFromSuperlayer()
        fill.cornerRadius = radius
        fill.cornerCurve = .continuous
        fill.backgroundColor = palette.background.cgColor(in: appearance)
        hairline.fillColor = nil
        hairline.lineWidth = 0.5
        hairline.strokeColor = NSColor.labelColor.opacity(0.3).cgColor(in: appearance)
        if fill.superlayer == nil { content.layer?.insertSublayer(fill, at: 0); content.layer?.addSublayer(hairline) }
      }
      needsLayout = true
    }

    override func layout() {
      super.layout()
      guard let toast else { return }
      content.frame = bounds
      setScale(scale, animation: nil)
      let radius = Metrics.tabRowCornerRadius
      glass?.frame = bounds
      fill.frame = bounds
      hairline.frame = bounds
      hairline.path = Shapes.continuous(bounds.insetBy(dx: 0.25, dy: 0.25), radius: radius - 0.25)
      emboss.update(rect: bounds, cornerRadius: radius, dark: ColorMath.isDark(effectiveAppearance), isOn: true)
      emboss.light.zPosition = 5
      let x: CGFloat = 18
      var y: CGFloat = 15
      let rowHeight = titleRowHeight
      let iconFrame = Pixel.centered(icon.bounds.size, on: CGPoint(x: x + icon.bounds.width / 2, y: y + rowHeight / 2),
                                        scale: window?.backingScaleFactor ?? 2)
      icon.position = CGPoint(x: iconFrame.midX, y: iconFrame.midY)
      let ds = dismiss.fittingSize
      dismiss.frame = CGRect(x: bounds.width - 18 - ds.width, y: y + (rowHeight - ds.height) / 2, width: ds.width, height: ds.height)
      let ts = title.intrinsicContentSize
      let titleEnd = toast.showsDismissButton ? dismiss.frame.minX - 8 : bounds.width - 18
      title.frame = CGRect(x: x + 30 - 2, y: y + (rowHeight - ts.height) / 2, width: min(ts.width, max(0, titleEnd - x - 30 + 4)), height: ts.height)
      y += rowHeight
      let left = x + 30
      if !toast.text.isEmpty {
        text.preferredMaxLayoutWidth = inner
        let s = text.intrinsicContentSize
        y += 5
        text.frame = CGRect(x: left - 2, y: y, width: inner + 4, height: ceil(s.height))
        y += ceil(s.height)
      }
      if !struck.isHidden {
        let s = struck.intrinsicContentSize
        y += 5
        struck.frame = CGRect(x: left - 2, y: y, width: min(s.width, inner + 4), height: s.height)
        y += s.height
      }
      caps.forEach { $0.removeFromSuperlayer() }
      caps = []
      keysFrame.isHidden = toast.keys.isEmpty
      if !toast.keys.isEmpty {
        y += 5
        let rowHeight = keysRowHeight
        keysFrame.frame = CGRect(x: left, y: y, width: inner, height: rowHeight)
        var cx = left
        if !keysLabel.isHidden {
          let s = keysLabel.intrinsicContentSize
          keysLabel.frame = CGRect(x: cx - 2, y: y + (rowHeight - s.height) / 2, width: s.width, height: s.height)
          cx += s.width - 4 + 6
        }
        // The caps 3 pt apart (the toast's `HStack(spacing: 3)` of KeyCapViews).
        if let host = content.layer {
          _ = Keycap.place(capsDrawn, in: &caps, parent: host, x: cx, midY: y + rowHeight / 2, scale: window?.backingScaleFactor ?? 2, spacing: 3)
          for cap in caps { cap.zPosition = 1 }
        }
        y += rowHeight
      }
      if toast.action != nil {
        y += 5
        let ps = primary.fittingSize
        primary.frame = CGRect(x: left, y: y, width: ps.width, height: ps.height)
        if !secondary.isHidden {
          let ss = secondary.fittingSize
          secondary.frame = CGRect(x: primary.frame.maxX + 16, y: y, width: ss.width, height: ss.height)
        }
        y += ps.height
        if !more.isEmpty {
          y += 5
          var mx = left
          var rowHeight: CGFloat = 0
          for pill in more {
            let s = pill.fittingSize
            pill.frame = CGRect(x: mx, y: y, width: s.width, height: s.height)
            mx += s.width + 16
            rowHeight = max(rowHeight, s.height)
          }
          y += rowHeight
        }
      }
      if let progress = toast.progress {
        y += 5 + 5
        let w = bounds.width - 36
        progressTrack.frame = CGRect(x: x, y: y, width: w, height: 3)
        progressBar.frame = CGRect(x: x, y: y, width: w * max(0, min(1, progress)), height: 3)
      }
    }
  }

  /// The ✕ and the action pills (`ToastActionPill`): 12 pt semibold rounded title and its arrow, 4 pt apart.
  final class PillButton: NSView {
    /// The first click into a window that isn't key (or with Dew behind) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var action: (() -> Void)?
    private let label = Label(labelWithString: "")
    private let glyph = StillLayer()

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      addSubview(label)
      layer?.addSublayer(glyph)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    /// Out of the accessibility tree while the stack is faded out with its window.
    override func isAccessibilityElement() -> Bool { super.isAccessibilityElement() && AccessibilityFixes.isDrawn(self) && isDrawnUp() }
    /// A button to VoiceOver, named by its words: its title isn't a text of its own.
    override func accessibilityChildren() -> [Any]? { AccessibilityFixes.withoutTexts(super.accessibilityChildren() ?? []) }

    /// VoiceOver's press does the pill's action (Undo, the second action, ✕, a more pill); not on a card that isn't
    /// shown (leaving, or faded past the third).
    override func accessibilityPerformPress() -> Bool {
      // Not on a card sliding out: its opacity holds while it goes, so the drawn check alone lets a cached press
      // through.
      var card: NSView? = superview
      while let view = card, !(view is Card) { card = view.superview }
      guard let action, isAccessibilityElement(), (card as? Card)?.isLeaving != true else { return false }
      action()
      return true
    }

    private var glyphSize = CGSize.zero
    private var hasTitle = false
    private var titleText: String?
    /// The action's shortcut (`ContentKeyCapRow(keys:, size: 18, style: .text)`) in place of the arrow: "Undo ⌘Z".
    private var keyDrawn: [Keycap.Drawn] = []
    private var keyLayers: [CALayer] = []
    private var keysWidth: CGFloat { keyDrawn.reduce(0) { $0 + $1.layout.width } }

    func showKeys(_ keys: [String], colors: PaletteColors, appearance: NSAppearance) {
      // `ContentKeyCapRow(style: .text)`: one tight line of text, "⌘Z" (`KeycapText`).
      keyDrawn = Keycap.row(keys, size: 18, style: .text, colors: colors, appearance: appearance, scale: window?.backingScaleFactor ?? 2)
      // VoiceOver reads the keys after the title, as the button's `KeycapText` label joins it ("Undo, command Z").
      if !keys.isEmpty { setAccessibilityLabel(([titleText] + [Keycap.spokenKeys(keys)]).compactMap { $0 }.joined(separator: ", ")) }
      needsLayout = true
    }

    func style(symbol: String?, title: String?, color: NSColor, appearance: NSAppearance) {
      hasTitle = title != nil
      titleText = title
      label.isHidden = title == nil
      if let title {
        let rounded = DewType.font(12, weight: .semibold, design: .rounded)
        label.attributedStringValue = NSAttributedString(string: title, attributes: [.font: rounded, .foregroundColor: color])
        setAccessibilityLabel(title)
      } else {
        setAccessibilityLabel("Dismiss")
      }
      if let symbol, let image = SymbolImages.image(symbol, pointSize: title == nil ? 13 : 12, weight: .semibold, color: color,
                                                   appearance: appearance, scale: window?.backingScaleFactor ?? 2) {
        glyph.isHidden = false
        image.apply(to: glyph)
        glyphSize = image.size
      } else {
        glyph.isHidden = true
        glyphSize = .zero
      }
      needsLayout = true
    }

    override var fittingSize: NSSize {
      let s = hasTitle ? label.intrinsicContentSize : .zero
      let trailing = !keyDrawn.isEmpty ? keysWidth : glyphSize.width
      let w = (hasTitle ? s.width - 4 : 0) + (trailing > 0 ? (hasTitle ? 4 : 0) + trailing : 0)
      // (The keys' line at its own height, `KeycapText`'s `fixedSize`.)
      return NSSize(width: w, height: max(s.height, glyphSize.height, keyDrawn.map(\.layout.height).max() ?? 0))
    }

    override func layout() {
      super.layout()
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
      let gx = hasTitle ? s.width - 4 + 4 : 0
      glyph.frame = CGRect(x: gx, y: (bounds.height - glyphSize.height) / 2, width: glyphSize.width, height: glyphSize.height)
      keyLayers.forEach { $0.removeFromSuperlayer() }
      keyLayers = []
      if let host = layer, !keyDrawn.isEmpty {
        _ = Keycap.place(keyDrawn, in: &keyLayers, parent: host, x: gx, midY: bounds.midY, scale: window?.backingScaleFactor ?? 2)
      }
    }

    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      // Where it's drawn, as the stack's hit test has it: on an older card it's scaled, and moving while it grows.
      guard bounds.contains(drawnLocation(of: event)) else { return }
      action?()
    }
  }
}

private extension NSView {
  /// Where `event` is on this view as it's drawn now (`Toasts.drawnPoint`: a card's depth scale, and its motion), in its
  /// points; a view outside a stack, as AppKit has it.
  func drawnLocation(of event: NSEvent) -> NSPoint {
    var up = superview
    while let view = up, !(view is Toasts) { up = view.superview }
    guard let stack = up as? Toasts else { return convert(event.locationInWindow, from: nil) }
    return stack.drawnPoint(stack.convert(event.locationInWindow, from: nil), in: self)
  }

  /// None of its ancestors is faded out (a layer's opacity, which `AccessibilityFixes.isDrawn` reads for the view alone):
  /// the stack at 0 while its window isn't key, a card sliding away.
  func isDrawnUp() -> Bool {
    var view = superview
    while let current = view {
      if current.alphaValue <= 0.01 || (current.layer?.opacity ?? 1) <= 0.01 { return false }
      view = current.superview
    }
    return true
  }
}

/// The main window's toast layer (Content/Feedback/ToastLayerHost.swift's `ToastHostingView`, in AppKit): the stack in a
/// view of its own over the root's layers, laid out by itself, so a toast posted, dismissed or updated (a download's
/// progress) doesn't lay out the shell. The root only gives it the window's
/// size. It takes clicks and the pointer only on a card or Clear all (the stack's own hit test); beside them they reach
/// what's under it. Not made with `AppState.toastsInRoot` (`DEW_TOASTS_IN_ROOT=1`): the root holds the stack then.
@MainActor
final class ToastHostingView: NSView {
  /// Where the layer takes clicks: the stack's cards' and Clear all's frames, in the layer's coordinates (top-left
  /// origin).
  @MainActor final class HitArea {
    fileprivate weak var host: ToastHostingView?
    var rects: [CGRect] {
      guard let host else { return [] }
      return host.stack.hitRects(in: host)
    }
  }

  let hitArea = HitArea()
  let stack: Toasts
  /// Parity stub for `MainWindowController.scheduleToastLayerTeardown` (the app keeps its toast layer in `RootView`).
  var isExiting: Bool { false }
  /// Layout passes of the toast layer (perf harness: what the root's `SidebarCellCounters.rootLayouts` doesn't count).
  static var layouts = 0

  init(stack: Toasts) {
    self.stack = stack
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = stack.isHidden
    addSubview(stack)
    stack.inToastLayer = true
    hitArea.host = self
    stack.onVisibilityChanged = { [weak self] visible in
      self?.isHidden = !visible
    }
    stack.asksForLayout = { [weak self] in
      guard let self else { return }
      if !self.stack.isHidden { self.isHidden = false }
      self.needsLayout = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The window's size, from the root's layout: a resize moves the stack at once (`Toasts.place`).
  func place(size: CGSize) {
    let frame = CGRect(origin: .zero, size: size)
    if self.frame != frame { self.frame = frame }
    stack.place(size: size)
  }

  override func layout() {
    super.layout()
    Self.layouts += 1
    stack.layOutPending()
  }

  /// Only what the stack takes (a card, Clear all); never the layer itself.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  /// The toast layer in `view`'s tree (the window's frame view or content view: the app's layer is in the root), if
  /// it has one (tests).
  static func find(in view: NSView) -> ToastHostingView? {
    if let host = view as? ToastHostingView { return host }
    for subview in view.subviews {
      if let host = find(in: subview) { return host }
    }
    return nil
  }
}
