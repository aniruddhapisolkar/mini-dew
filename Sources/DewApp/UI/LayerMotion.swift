import AppKit
import DewCore
import QuartzCore

/// Moves a layer to its new state on the animation the change was made under (the app's transaction,
/// `AnimationTransaction`), in Core Animation: the model value is set at once (hit testing and layout see the end
/// state), and the motion runs on the render server.
///
/// A change while a motion of the same property runs is added on top of it (`isAdditive`, from old − new to 0), so
/// overlapping springs sum; the curve itself is the animation's (`Animation.caAnimation`). With no
/// animation a changed value changes at once, and any motion of it stops; an unchanged one leaves its motion running.
///
/// Every motion it adds shows its start until it begins (`startsShown`): the model is already at the end, and a frame
/// the render server drew before the motion's begin time showed that end for a frame or two, then jumped back to the
/// start.
///
/// The new value and its motion go in one transaction, committed together: set in a begin/commit of its own with no
/// transaction open yet in that turn (nothing else changed a layer first), the value went to the screen at once and its
/// motion a frame later, so that frame showed the end. Lazy Search's close: the dim gone for a frame, then back at 85 %
/// and fading (found 26 Nov; `ui/lazy search: the dim lifts once*`). The open didn't (its `isHidden = false` had
/// opened the turn's transaction first). A view's frame needs no transaction of its own: AppKit sets it in the turn's.
///
/// `gated`: whether "Enable animations" off makes the change instant. A site that keeps moving with animations off (the
/// permission guide's among them) passes `gated: false`.
@MainActor
enum LayerMotion {
  /// While set, a frame changed with no animation leaves the frame motions under way running instead of stopping them at
  /// their ends: they are additive offsets, so they die away around the new frame. The root sets it for one layout pass,
  /// a divider drag's plain resize while the spring of its crossing of the panel's minimum still runs (the cards track
  /// the pointer with that spring settling under them), and Setup's dragged app tile following the pointer while its
  /// move back from a pinned page place settles (`SetupView.movePickDrag`). Frames only (`set(_:frame:)`); false
  /// everywhere else.
  static var leavesMotionsRunning = false
  private static func runs(_ animation: Animation?, gated: Bool) -> Animation? {
    guard let animation else { return nil }
    return !gated || AnimationPolicy.app.enabled ? animation : nil
  }

  /// `animation` with its start held before it begins (`fillMode` backwards). Added in the turn the model took its end
  /// value, it begins when that transaction commits, and the window server's first frame after the change can be drawn
  /// for a time before that: with the default fill (removed) that frame showed the model, the end state, for a frame or
  /// two before every glide and slide ("Your buttons"' glide and the editor panel's slide). Held, it shows its
  /// from-value (an additive motion's whole delta: the start) until then. A fill the curve already set (a delay's) stays.
  static func startsShown(_ animation: CAAnimation) {
    if animation.fillMode == .removed { animation.fillMode = .backwards }
    if animation.fillMode == .forwards { animation.fillMode = .both }
  }

  /// The layer's frame (in its superlayer's coordinates): bounds size and position, each animated.
  static func set(_ layer: CALayer, frame: CGRect, animation: Animation?, gated: Bool = true) {
    let oldBounds = layer.bounds
    let oldPosition = layer.position
    let newBounds = CGRect(origin: oldBounds.origin, size: frame.size)
    let newPosition = CGPoint(x: frame.minX + layer.anchorPoint.x * frame.width, y: frame.minY + layer.anchorPoint.y * frame.height)
    // Unchanged: a motion under way goes on (an update that changes nothing here never ends a slide).
    guard oldBounds.size != newBounds.size || oldPosition != newPosition else { return }
    CATransaction.begin()
    defer { CATransaction.commit() }
    CATransaction.setDisableActions(true)
    layer.bounds = newBounds
    layer.position = newPosition
    guard let animation = runs(animation, gated: gated) else {
      if !leavesMotionsRunning {
        stop(layer, "bounds.size")
        stop(layer, "position")
      }
      return
    }
    if oldBounds.size != newBounds.size {
      add(animation, to: layer, keyPath: "bounds.size",
          delta: NSValue(size: CGSize(width: oldBounds.width - newBounds.width, height: oldBounds.height - newBounds.height)),
          zero: NSValue(size: .zero))
    }
    if oldPosition != newPosition {
      add(animation, to: layer, keyPath: "position",
          delta: NSValue(point: CGPoint(x: oldPosition.x - newPosition.x, y: oldPosition.y - newPosition.y)),
          zero: NSValue(point: .zero))
    }
  }

  /// A layer-backed view's frame: AppKit's frame is set at once (layout and hit testing see the end), and its layer's
  /// position and size run to it on `animation`, additively. Views that flip their sublayers (`isFlipped`) keep the
  /// deltas in the same top-down coordinates.
  static func set(_ view: NSView, frame: CGRect, animation: Animation?, gated: Bool = true) {
    let old = view.frame
    guard old != frame else { return }
    // Subviews it resizes by their autoresizing masks move on the same curve (every frame inside moves together; the
    // report's overlay jumped to its end inside a card still growing).
    let resized = view.autoresizesSubviews ? view.subviews.filter { !$0.autoresizingMask.isEmpty }.map { ($0, $0.frame) } : []
    view.frame = frame
    guard let layer = view.layer else { return }
    guard let animation = runs(animation, gated: gated) else {
      if !leavesMotionsRunning {
        stop(layer, "bounds.size")
        stop(layer, "position")
      }
      return
    }
    for (child, before) in resized where child.frame != before {
      animate(child, from: before, animation: animation)
    }
    animate(view, from: old, animation: animation)
  }

  /// A view sliding away toward `frame` (in its superview's coordinates) on `animation`, its frame left where it is:
  /// only its layer moves (and resizes), as `set(_:frame:)` would move it, held at the end once there. `stop` of its
  /// `position` and `bounds.size` ends it, as does a `set(_:frame:)` with no animation outside `leavesMotionsRunning`;
  /// an animated `set` adds on top of it; `handBack` turns it into the frame motion `set` would have made. For what
  /// leaves to where it isn't drawn (out of its superview's bounds): moved there at once, as `set(_:frame:)` does,
  /// AppKit stopped drawing its text views (out of every ancestor's bounds, their visible rect was empty) while the layer
  /// still showed them on the way, so only what its layers draw themselves went on sliding (a toast's icon and key caps,
  /// without its words). Its motions' keys, or nil (nothing added) with no animation to run: the caller moves the frame
  /// itself.
  @discardableResult
  static func slide(_ view: NSView, toward frame: CGRect, animation: Animation?, gated: Bool = true) -> [String]? {
    let old = view.frame
    guard old != frame, let layer = view.layer, let animation = runs(animation, gated: gated) else { return nil }
    var keys: [String] = []
    func hold(_ keyPath: String, to value: NSValue, zero: NSValue) {
      guard let basic = animation.caAnimation(keyPath: keyPath, in: layer) as? CABasicAnimation else { return }
      basic.fromValue = zero
      basic.toValue = value
      basic.isAdditive = true
      basic.fillMode = .both
      basic.isRemovedOnCompletion = false
      serial &+= 1
      let key = "dew.\(keyPath).\(serial)"
      layer.add(basic, forKey: key)
      keys.append(key)
      ShellPerfCounters.motion(basic.duration / Double(basic.speed == 0 ? 1 : basic.speed))
    }
    // The reverse of `animate`'s deltas: from nothing to the whole change.
    if old.size != frame.size {
      hold("bounds.size", to: NSValue(size: CGSize(width: frame.width - old.width, height: frame.height - old.height)), zero: NSValue(size: .zero))
    }
    let dx = (frame.minX + layer.anchorPoint.x * frame.width) - (old.minX + layer.anchorPoint.x * old.width)
    var dy = (frame.minY + layer.anchorPoint.y * frame.height) - (old.minY + layer.anchorPoint.y * old.height)
    if let superlayer = layer.superlayer, !superlayer.contentsAreFlipped() { dy = -dy }
    if dx != 0 || dy != 0 { hold("position", to: NSValue(point: CGPoint(x: dx, y: dy)), zero: NSValue(point: .zero)) }
    return keys.isEmpty ? nil : keys
  }

  /// A slide under way (`slide`, its keys) handed back as the frame motion `set(_:frame:)` would have made for it: the
  /// frame goes to the slide's end (`frame`) and the rest of the way runs as additive motions from where the layer is
  /// drawn to there, on the same curve from the same start, so nothing drawn moves. Motions added after, an animated
  /// `set` of the frame among them, add on top of them as they would have on `set`'s (a toast stack coming back up
  /// mid-way down turns from where it is, as before `slide`). A motion gone or done is simply dropped.
  static func handBack(_ view: NSView, slide keys: [String], to frame: CGRect) {
    var backs: [CABasicAnimation] = []
    if let layer = view.layer {
      for key in keys {
        // The same curve and begin time, from the whole change back to none: at every moment the slide's offset less
        // its whole.
        if let running = layer.animation(forKey: key) as? CABasicAnimation, let back = running.copy() as? CABasicAnimation {
          if let end = (running.toValue as? NSValue)?.pointValue, running.keyPath == "position" {
            back.fromValue = NSValue(point: CGPoint(x: -end.x, y: -end.y))
            back.toValue = NSValue(point: .zero)
          } else if let end = (running.toValue as? NSValue)?.sizeValue, running.keyPath == "bounds.size" {
            back.fromValue = NSValue(size: CGSize(width: -end.width, height: -end.height))
            back.toValue = NSValue(size: .zero)
          } else {
            layer.removeAnimation(forKey: key)
            continue
          }
          back.isRemovedOnCompletion = true
          backs.append(back)
        }
        layer.removeAnimation(forKey: key)
      }
    }
    view.frame = frame
    guard let layer = view.layer else { return }
    for back in backs {
      serial &+= 1
      layer.add(back, forKey: "dew.\(back.keyPath ?? "position").\(serial)")
    }
  }

  /// The additive motion of a view's layer from `old` to its current frame.
  private static func animate(_ view: NSView, from old: CGRect, animation: Animation) {
    let frame = view.frame
    guard let layer = view.layer else { return }
    if old.size != frame.size {
      add(animation, to: layer, keyPath: "bounds.size",
          delta: NSValue(size: CGSize(width: old.width - frame.width, height: old.height - frame.height)), zero: NSValue(size: .zero))
    }
    let dx = (old.minX + layer.anchorPoint.x * old.width) - (frame.minX + layer.anchorPoint.x * frame.width)
    var dy = (old.minY + layer.anchorPoint.y * old.height) - (frame.minY + layer.anchorPoint.y * frame.height)
    if let superlayer = layer.superlayer, !superlayer.contentsAreFlipped() { dy = -dy }
    if dx != 0 || dy != 0 {
      add(animation, to: layer, keyPath: "position", delta: NSValue(point: CGPoint(x: dx, y: dy)), zero: NSValue(point: .zero))
    }
  }

  /// A shape layer's path (paths aren't additive: a running motion starts from where it is now).
  static func set(_ layer: CAShapeLayer, path: CGPath, animation: Animation?, gated: Bool = true) {
    // Unchanged: a motion under way goes on. A layout pass mid-motion restarted it from where it showed, with no speed;
    // in the turn it began (no presentation yet) it removed it, and the path snapped to its end (seen in an audit).
    if let current = layer.path, current == path { return }
    let from = (layer.presentation() ?? layer).path
    CATransaction.begin()
    defer { CATransaction.commit() }
    CATransaction.setDisableActions(true)
    layer.path = path
    guard let animation = runs(animation, gated: gated), let from, from != path else {
      layer.removeAnimation(forKey: "dew.path")
      return
    }
    let motion = animation.caAnimation(keyPath: "path", in: layer)
    if let basic = motion as? CABasicAnimation {
      basic.fromValue = from
      basic.toValue = path
    }
    startsShown(motion)
    layer.add(motion, forKey: "dew.path")
  }

  /// Runs `done` once `animation` has played out on `layer`'s clock: a motion of nothing on its curve, in a transaction of
  /// its own. A timer runs on the wall clock, which developer mode's Slow motion doesn't slow (it slows the window's
  /// layers), so a timer of the motion's length ended a slowed motion early. With nothing to run (no animation, or
  /// animations off while `gated`), at once.
  static func after(_ animation: Animation?, on layer: CALayer, gated: Bool = true, _ done: @escaping @MainActor () -> Void) {
    guard let animation = runs(animation, gated: gated) else { return done() }
    CATransaction.begin()
    CATransaction.setCompletionBlock { MainActor.assumeIsolated { done() } }
    let hold = animation.caAnimation(keyPath: "opacity", in: layer)
    if let basic = hold as? CABasicAnimation {
      basic.isAdditive = true
      basic.fromValue = 0
      basic.toValue = 0
    }
    serial &+= 1
    layer.add(hold, forKey: "hold.\(serial)")
    CATransaction.commit()
  }

  /// A scalar property (opacity, corner radius…), additive like frames.
  static func set(_ layer: CALayer, _ keyPath: String, to value: CGFloat, animation: Animation?, gated: Bool = true) {
    let old = (layer.value(forKeyPath: keyPath) as? CGFloat) ?? value
    // Unchanged: a motion under way goes on, as the frame's does (an ordinary layout pass setting the same opacity with
    // no animation cut a fade short).
    guard old != value else { return }
    CATransaction.begin()
    defer { CATransaction.commit() }
    CATransaction.setDisableActions(true)
    layer.setValue(value, forKeyPath: keyPath)
    guard let animation = runs(animation, gated: gated) else {
      stop(layer, keyPath)
      return
    }
    add(animation, to: layer, keyPath: keyPath, delta: old - value, zero: CGFloat(0))
  }

  /// A fade in for a view just added: from clear to its opacity on `animation`; nothing to do without one (or with
  /// animations off while `gated`), so it shows at once. Call it after the view is in place.
  static func fadeIn(_ view: NSView, animation: Animation?, gated: Bool = true) {
    guard runs(animation, gated: gated) != nil else { return }
    view.wantsLayer = true
    guard let layer = view.layer else { return }
    let full = CGFloat(layer.opacity)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.opacity = 0
    CATransaction.commit()
    set(layer, "opacity", to: full, animation: animation, gated: gated)
  }

  /// A fade out for a view leaving its layout. The view goes at once (no clicks, nothing for VoiceOver or E2E to find,
  /// a quick toggle back makes a new one beside nothing), and a still of it as drawn fades out where it was: under
  /// `below` when given (so it keeps its place in the stack, under what comes after it), else on top. Without an
  /// animation (or with animations off while `gated`, or off screen) it just goes.
  static func fadeOut(_ view: NSView, below: NSView? = nil, animation: Animation?, gated: Bool = true) {
    guard let animation = runs(animation, gated: gated), let parent = view.superview, let parentLayer = parent.layer,
          let still = still(of: view) else {
      view.removeFromSuperview()
      return
    }
    let ghost = ghostLayer(still, of: view)
    ghost.frame = view.frame
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let below, below.superview === parent, let belowLayer = below.layer, belowLayer.superlayer === parentLayer {
      parentLayer.insertSublayer(ghost, below: belowLayer)
    } else {
      ghost.zPosition = 10_000
      parentLayer.addSublayer(ghost)
    }
    view.removeFromSuperview()
    CATransaction.commit()
    fade(ghost, animation: animation, gated: gated)
  }

  /// A view's contents rebuilt by `change` (rows made again for another mode) on `animation`, fading what comes and
  /// goes: the new contents show at once, under a still of the old ones (the view's layer tree as drawn, its own fill
  /// included) that fades out over them. What is the same in both shows no change; what comes in shows through as the
  /// still fades; what leaves fades with it. With no animation (or animations off while `gated`, or off screen) only
  /// `change` runs, laid out at once. `backing` fills the still behind the old contents, for a view with no fill of its
  /// own (it lies on a card): what the card shows, so the still hides the new contents as an opaque view's does.
  static func crossfadeContents(_ view: NSView, animation: Animation?, gated: Bool = true, backing: CGColor? = nil,
                                _ change: () -> Void) {
    guard let animation = runs(animation, gated: gated), let layer = view.layer, let still = still(of: view) else {
      change()
      return
    }
    change()
    view.layoutSubtreeIfNeeded()
    let ghost = ghostLayer(still, of: view)
    ghost.frame = layer.bounds
    ghost.backgroundColor = backing
    // Over every subview's layer, whatever order AppKit keeps them in.
    ghost.zPosition = 10_000
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.addSublayer(ghost)
    CATransaction.commit()
    fade(ghost, animation: animation, gated: gated)
  }

  /// `view`'s layer tree as drawn now, at its window's scale and in its window's color space; nil off screen or empty.
  private static func still(of view: NSView) -> CGImage? {
    guard let window = view.window, let layer = view.layer, view.bounds.width >= 1, view.bounds.height >= 1 else { return nil }
    let scale = window.backingScaleFactor
    let width = Int(ceil(view.bounds.width * scale)), height = Int(ceil(view.bounds.height * scale))
    let space = window.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
    // Core Animation draws a layer from its top left when the view is flipped, from its bottom left otherwise.
    if layer.contentsAreFlipped() {
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: scale, y: -scale)
    } else {
      context.scaleBy(x: scale, y: scale)
    }
    (layer.presentation() ?? layer).render(in: context)
    return context.makeImage()
  }

  /// A layer showing `still`, shaped as `view`'s own layer (its corners).
  private static func ghostLayer(_ still: CGImage, of view: NSView) -> CALayer {
    let ghost = StillLayer()
    // E2E's `expectMotion` reads a fading still's opacity by this name.
    ghost.name = "dew.fading"
    ghost.contents = still
    ghost.contentsScale = view.window?.backingScaleFactor ?? 2
    ghost.cornerRadius = view.layer?.cornerRadius ?? 0
    ghost.cornerCurve = view.layer?.cornerCurve ?? .circular
    ghost.masksToBounds = true
    return ghost
  }

  /// `ghost` faded out on `animation` and gone when its fade ends, in the layer's own time (a held clock holds it too),
  /// not after a wall-clock delay.
  private static func fade(_ ghost: CALayer, animation: Animation, gated: Bool) {
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak ghost] in MainActor.assumeIsolated { ghost?.removeFromSuperlayer() } }
    set(ghost, "opacity", to: 0, animation: animation, gated: gated)
    CATransaction.commit()
  }

  /// A property that can't add (a color, a transform's scale): from where it shows now to `value`, replacing a motion
  /// already running (it restarts from the shown value without its speed).
  static func replace(_ layer: CALayer, _ keyPath: String, to value: Any, animation: Animation?, gated: Bool = true) {
    // Unchanged: a motion under way goes on (a layout pass with nothing new removed it, or restarted it without its speed).
    if let current = layer.value(forKeyPath: keyPath) as AnyObject?, current.isEqual(value) { return }
    let shown = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
    CATransaction.begin()
    defer { CATransaction.commit() }
    CATransaction.setDisableActions(true)
    layer.setValue(value, forKeyPath: keyPath)
    guard let animation = runs(animation, gated: gated), let shown else {
      layer.removeAnimation(forKey: "dew.\(keyPath)")
      return
    }
    let motion = animation.caAnimation(keyPath: keyPath, in: layer)
    guard let basic = motion as? CABasicAnimation else { return }
    basic.fromValue = shown
    basic.toValue = value
    startsShown(basic)
    layer.add(basic, forKey: "dew.\(keyPath)")
    ShellPerfCounters.motion(basic.duration / Double(basic.speed == 0 ? 1 : basic.speed))
  }

  /// A still layer's picture swapped on `animation`'s own curve: a copy of it as it shows now (its picture, frame and
  /// opacity) fades out over it while it fades in from nothing to its new opacity, both on the curve, so a spring stays
  /// a spring (a `CATransition` takes only a cubic Bézier). `change` gives the layer its new
  /// picture, frame, opacity and hiding at once (no animation of its own): hidden after it, only the copy fades (a
  /// removal); hidden before it, only the layer fades in (an insertion). With no animation, or animations off while
  /// `gated`, only `change` runs and a fade of the layer's opacity stops.
  static func crossfade(_ layer: CALayer, animation: Animation?, gated: Bool = true, _ change: () -> Void) {
    // The change and both fades in one transaction, as the setters above (the type's note).
    CATransaction.begin()
    defer { CATransaction.commit() }
    guard let animation = runs(animation, gated: gated), let superlayer = layer.superlayer else {
      change()
      stop(layer, "opacity")
      return
    }
    let shownOpacity = CGFloat(layer.isHidden || layer.contents == nil ? 0 : (layer.presentation() ?? layer).opacity)
    CATransaction.setDisableActions(true)
    if shownOpacity > 0 {
      let ghost = StillLayer()
      ghost.contents = layer.contents
      ghost.contentsScale = layer.contentsScale
      ghost.contentsGravity = layer.contentsGravity
      ghost.frame = layer.frame
      ghost.opacity = 0
      superlayer.insertSublayer(ghost, above: layer)
      // Gone when its own fade ends: the fade's group completes after the outer commit has started it
      // and it has run its course, or as soon as it's removed (the copy taken out, or a fade that couldn't be made).
      CATransaction.begin()
      CATransaction.setCompletionBlock { [weak ghost] in
        MainActor.assumeIsolated { ghost?.removeFromSuperlayer() }
      }
      add(animation, to: ghost, keyPath: "opacity", delta: shownOpacity, zero: CGFloat(0))
      CATransaction.commit()
    }
    change()
    stop(layer, "opacity")
    if !layer.isHidden, layer.opacity > 0 {
      add(animation, to: layer, keyPath: "opacity", delta: -CGFloat(layer.opacity), zero: CGFloat(0))
    }
  }

  private static var serial = 0

  /// Stops every motion of `keyPath` on the layer (the value is already at its end).
  static func stop(_ layer: CALayer, _ keyPath: String) {
    for key in layer.animationKeys() ?? [] where key.hasPrefix("dew.\(keyPath).") || key == "dew.\(keyPath)" {
      layer.removeAnimation(forKey: key)
    }
  }

  private static func add(_ animation: Animation, to layer: CALayer, keyPath: String, delta: Any, zero: Any) {
    let motion = animation.caAnimation(keyPath: keyPath, in: layer)
    guard let basic = motion as? CABasicAnimation else { return }
    basic.fromValue = delta
    basic.toValue = zero
    basic.isAdditive = true
    startsShown(basic)
    // A key of its own each time, so an overlapping change adds instead of replacing (`AnimationTransaction` sums them).
    serial &+= 1
    layer.add(basic, forKey: "dew.\(keyPath).\(serial)")
    ShellPerfCounters.motion(basic.duration / Double(basic.speed == 0 ? 1 : basic.speed))
  }
}
