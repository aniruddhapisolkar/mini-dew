import AppKit
import DewCore
import QuartzCore

/// A page card's faint fill or its outline and typing glow (PaneCardViews.swift's `PeekCardEdgesView`, the same layer
/// properties), as a layer the card moves with its own animation: the slides run on the render server, so every layer
/// of the card carries the slide's animation itself (`LayerMotion`). A change of color, width or glow (typing starts
/// or stops) eases over on the Peek's spring; the typing look itself (the width, the glow coming or going) only when
/// the person pressed a key, clicked or scrolled in the last second, else at once
/// (`PeekCardEdgesView.lookSpringAfterInput`: a page moving the focus by script, like Speedometer, would keep a spring
/// redrawing the window).
///
/// No glow, no shadow: its opacity goes to 0 at once, or once a fading glow is out (the outline sits over the whole
/// page, and a shadow there is drawn again on every page frame). The glow's shape is given as a path (the ring the
/// border draws), so the render server never works it out from the layer's pixels in a pass of its own: at rest. While
/// the card's size springs, the path is off and the glow comes from the border's own pixels, so it stays on the border
/// on every frame (a path can't add onto a running motion as the frame's size does, so a sprung ring sat a fraction of
/// a point off it mid-spring); the ring is back once the last size motion is over.
@MainActor
final class CardEdges {
  let layer = StillLayer()
  private var look: PeekCardEdgesView.Look?
  private var baseFrame: CGRect = .zero
  private var restingHidden = false
  /// Bumped on every change of glow: a fade's end only takes the shadow away if no later change came.
  private var glowGeneration = 0
  private var hideGeneration = 0
  /// The typing look's own springs.
  private static let lookKeys = ["borderColor", "borderWidth", "shadowColor", "shadowPath"].map { "dew.edges.\($0)" }
  /// When the last size motion of the layer ends (`systemUptime`), while one runs: the glow has no path till then.
  private var sizeMotionEnds: TimeInterval?
  /// Bumped on every size motion: only the last one's end puts the ring back.
  private var sizeGeneration = 0

  init() {
    layer.cornerCurve = WindowCorners.layerCurve
    layer.shadowOffset = .zero
    layer.shadowRadius = 4
    layer.shadowOpacity = 0
    layer.actions = ["borderColor": NSNull(), "borderWidth": NSNull(), "shadowColor": NSNull(), "backgroundColor": NSNull(),
                     "cornerRadius": NSNull(), "shadowOpacity": NSNull(), "bounds": NSNull(), "position": NSNull(),
                     "shadowPath": NSNull(), "hidden": NSNull()]
  }

  private func effectiveFrame(for frame: CGRect, look: PeekCardEdgesView.Look?) -> CGRect {
    if let look, look.filled, look.fillBorderWidth > 0, look.fillBorderOutset > 0,
       frame.width > 0, frame.height > 0 {
      return frame.insetBy(dx: -look.fillBorderOutset, dy: -look.fillBorderOutset)
    }
    return frame
  }

  func place(_ frame: CGRect, animation: Animation?) {
    baseFrame = frame
    let target = effectiveFrame(for: frame, look: look)
    let resized = layer.bounds.size != target.size
    LayerMotion.set(layer, frame: target, animation: animation)
    // The glow follows the size (an outline only: the fill casts none). The size motion is timed with or without an
    // outline, so one that comes in while the size moves draws from the border too.
    guard resized else { return }
    sizeGeneration &+= 1
    guard let animation, AnimationPolicy.app.enabled else {
      // At once (any size motion stopped with it): the ring at the new size.
      sizeMotionEnds = nil
      if let look, !look.filled { setRing(look) }
      return
    }
    // Moving: no path till the motion (and any still running under it, which it adds onto) is over.
    let now = ProcessInfo.processInfo.systemUptime
    let ends = max(sizeMotionEnds ?? now, now + animation.duration)
    sizeMotionEnds = ends
    if let look, !look.filled {
      layer.removeAnimation(forKey: "dew.edges.shadowPath")
      layer.shadowPath = nil
    }
    let generation = sizeGeneration
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(ends - now))
      guard let self, self.sizeGeneration == generation, let look = self.look, !look.filled else { return }
      self.sizeMotionEnds = nil
      self.setRing(look)
    }
  }

  /// Whether a size motion runs (the glow draws from the border's pixels till it ends).
  private var sizeMoves: Bool { sizeMotionEnds.map { ProcessInfo.processInfo.systemUptime < $0 } ?? false }

  /// The glow's ring at the layer's size, at once.
  private func setRing(_ look: PeekCardEdgesView.Look) {
    layer.removeAnimation(forKey: "dew.edges.shadowPath")
    layer.shadowPath = Self.ring(in: layer.bounds, lineWidth: look.lineWidth, radius: look.cornerRadius)
  }

  func show(_ new: PeekCardEdgesView.Look, restingHidden newRestingHidden: Bool = false) {
    let animates = AnimationPolicy.app.enabled
    // Animations turned off while something moves: where it ends, at once.
    if !animates, layer.animationKeys()?.isEmpty == false {
      for key in Self.lookKeys { layer.removeAnimation(forKey: key) }
      glowGeneration &+= 1
      hideGeneration &+= 1
      if let look, !look.filled, look.glow.alpha == 0 { layer.shadowOpacity = 0 }
    }
    let restingChanged = !new.filled && (newRestingHidden != restingHidden || layer.isHidden != newRestingHidden)
    let old = look
    let lookChanged = new != old
    if !new.filled { restingHidden = newRestingHidden }
    guard lookChanged || restingChanged else { return }
    look = new
    layer.cornerRadius = new.cornerRadius
    if new.filled {
      layer.backgroundColor = new.color
      layer.borderColor = new.fillBorderColor
      layer.borderWidth = new.fillBorderWidth
      layer.shadowOpacity = 0
      // Update model frame directly without stopping any in-flight `bounds.size`/`position` slide springs.
      let target = effectiveFrame(for: baseFrame, look: new)
      if layer.frame != target {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = target
        CATransaction.commit()
      }
      return
    }
    if !newRestingHidden {
      hideGeneration &+= 1
      if layer.isHidden { layer.isHidden = false }
    }
    var glowFades = false
    var animatedOut = false
    if lookChanged {
      let ring = Self.ring(in: layer.bounds, lineWidth: new.lineWidth, radius: new.cornerRadius)
      let typingLookChanges = old.map { $0.lineWidth != new.lineWidth || ($0.glow.alpha > 0) != (new.glow.alpha > 0) } ?? false
      let eases = animates && (!typingLookChanges || Self.personJustActed)
      if !eases, layer.animationKeys()?.isEmpty == false {
        for key in Self.lookKeys { layer.removeAnimation(forKey: key) }
      }
      if eases, let old, !old.filled {
        let shown = layer.presentation() ?? layer
        if old.color != new.color { ease("borderColor", from: shown.borderColor, to: new.color); animatedOut = true }
        if old.lineWidth != new.lineWidth {
          ease("borderWidth", from: shown.borderWidth, to: new.lineWidth)
          animatedOut = true
          // The glow's ring widens or narrows with the border (while the size moves it has none: the border's pixels are it).
          if !sizeMoves, let from = shown.shadowPath { ease("shadowPath", from: from, to: ring) }
        }
        if old.glow != new.glow {
          ease("shadowColor", from: shown.shadowColor, to: new.glow)
          glowFades = old.glow.alpha > 0
          animatedOut = true
        }
      }
      if old?.glow != new.glow { glowGeneration &+= 1 }
      layer.borderColor = new.color
      layer.borderWidth = new.lineWidth
      PeekCardEdgesView.lastOutlineWidth = new.lineWidth
      layer.shadowColor = new.glow
      layer.shadowPath = sizeMoves ? nil : ring
      // No glow: no shadow pass at all, once a fading one is out.
      layer.shadowOpacity = new.glow.alpha > 0 || glowFades ? 1 : 0
      if glowFades, new.glow.alpha == 0 {
        let duration = PeekSpring.animation("shadowColor", from: nil, to: new.glow).duration
        let generation = glowGeneration
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(duration))
          guard let self, self.glowGeneration == generation else { return }
          self.layer.shadowOpacity = 0
        }
      }
    }
    if newRestingHidden {
      hideGeneration &+= 1
      let borderDelay = animatedOut ? PeekSpring.animation("borderWidth", from: nil, to: new.lineWidth).duration : 0
      let sizeDelay = sizeMotionEnds.map { max(0, $0 - ProcessInfo.processInfo.systemUptime) } ?? 0
      let delay = max(borderDelay, sizeDelay)
      if delay > 0 {
        let generation = hideGeneration
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: .seconds(delay))
          guard let self, self.hideGeneration == generation, self.restingHidden else { return }
          self.layer.isHidden = true
        }
      } else {
        layer.isHidden = true
      }
    }
  }

  /// The ring the layer's border draws: `lineWidth` wide, inside the bounds, its outer edge on the corner radius.
  private static func ring(in bounds: CGRect, lineWidth: CGFloat, radius: CGFloat) -> CGPath {
    let half = lineWidth / 2
    let rect = bounds.insetBy(dx: half, dy: half)
    guard rect.width > 0, rect.height > 0, lineWidth > 0 else { return CGMutablePath() }
    return Shapes.roundedRect(rect, radius: max(0, radius - half)).copy(strokingWithWidth: lineWidth, lineCap: .butt,
                                                                            lineJoin: .miter, miterLimit: 10)
  }

  /// `DEW_SHELL_TYPING_SPRING_ALWAYS=1`: the spring on every change, for measuring.
  private static let springAlways = ProcessInfo.processInfo.environment["DEW_SHELL_TYPING_SPRING_ALWAYS"] != nil
  private static var personJustActed: Bool {
    springAlways || ProcessInfo.processInfo.systemUptime - PageComebacks.lastInputAt < PeekCardEdgesView.lookSpringAfterInput
  }

  private func ease(_ keyPath: String, from: Any?, to: Any) {
    layer.add(PeekSpring.animation(keyPath, from: from, to: to), forKey: "dew.edges.\(keyPath)")
    // The E2E's count (KeyboardTypingSuites: a focus moved by the page's script starts none).
    if keyPath == "borderWidth" { PeekCardEdgesView.lookSpringsStarted += 1 }
  }
}

/// Four small clips of a continuous border, one at each corner. Nothing spans the web view or takes a click.
/// Each clip moves with its own corner of the page as the split, the sidebar or the window changes size.
@MainActor
final class SplitFocusCorners {
  private static let stroke: CGFloat = 3
  private static let reach: CGFloat = 24
  /// Top left, top right, bottom left, bottom right.
  private let clips = (0..<4).map { _ in StillLayer() }
  private let borders = (0..<4).map { _ in StillLayer() }

  init(on card: CALayer, above outline: CALayer) {
    for (clip, border) in zip(clips, borders) {
      clip.masksToBounds = true
      clip.zPosition = outline.zPosition
      border.cornerCurve = WindowCorners.layerCurve
      border.borderWidth = Self.stroke
      clip.addSublayer(border)
      card.addSublayer(clip)
    }
  }

  func place(in bounds: CGRect, radius: CGFloat, motion: Animation?) {
    // Leave a gap between two corners even when the window squeezes a pane below its usual minimum.
    let width = min(Self.reach, max(0, floor(bounds.width / 2) - 8))
    let height = min(Self.reach, max(0, floor(bounds.height / 2) - 8))
    // The opposite edges and their curves lie outside the clips, for any radius up to a whole corner's reach, so a
    // radius change (leaving Focus in fullscreen) moves no border.
    let extra = 2 * max(radius, Self.reach) + Self.stroke
    for (k, (clip, border)) in zip(clips, borders).enumerated() {
      let right = k % 2 == 1, bottom = k >= 2
      let frame = CGRect(x: right ? bounds.maxX - width : bounds.minX, y: bottom ? bounds.maxY - height : bounds.minY,
                         width: width, height: height)
      LayerMotion.set(clip, frame: frame, animation: motion)
      // On the clip's motion: a clip that shrinks keeps its stroke at the card's edge all the way.
      let edges = CGRect(x: right ? -extra : 0, y: bottom ? -extra : 0, width: width + extra, height: height + extra)
      LayerMotion.set(border, frame: edges, animation: motion)
      border.cornerRadius = radius
    }
  }

  func show(_ color: CGColor?) {
    for clip in clips { clip.isHidden = color == nil }
    guard let color else { return }
    for border in borders { border.borderColor = color }
  }
}
