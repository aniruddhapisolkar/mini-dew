import AppKit
import DewCore

/// A button's press bounce (DesignSystem/ButtonStyles.swift's `BouncyButtonStyle`): held down, the view shrinks to
/// `scale` about its center on an interactive spring; let go (or the pointer dragged off it), it springs back
/// (response 0.2, damping 0.3) past its size and settles.
@MainActor
final class PressBounce {
  let scale: CGFloat
  private(set) var isPressed = false

  init(scale: CGFloat) {
    self.scale = scale
  }

  /// `BouncyButtonStyle.tab`, `.workspace`.
  static var tab: PressBounce { PressBounce(scale: 0.98) }
  static var workspace: PressBounce { PressBounce(scale: 0.9) }

  func down(_ view: NSView) { set(true, view) }
  func up(_ view: NSView) { set(false, view) }

  /// A key's press with no pointer (⌘T on the New Page already shown, design rule M2): down, held the embossed press's
  /// 0.09 s, then back, about `point` in the view (its center when nil).
  func tap(_ view: NSView, about point: CGPoint? = nil) {
    set(true, view, about: point)
    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(0.09)) { [weak self, weak view] in
      guard let self, let view else { return }
      self.set(false, view, about: point)
    }
  }

  /// While held: pressed only with the pointer on the view.
  func dragged(_ event: NSEvent, in view: NSView) {
    guard isPressed || event.type == .leftMouseDragged else { return }
    set(view.bounds.contains(view.convert(event.locationInWindow, from: nil)), view)
  }

  private func set(_ pressed: Bool, _ view: NSView, about point: CGPoint? = nil) {
    guard pressed != isPressed, let layer = view.layer else { return }
    isPressed = pressed
    let s = pressed ? scale : 0.9999
    // About the view's center (or `point`), whatever its layer's anchor.
    let center = point ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    let dx = center.x - view.bounds.width * layer.anchorPoint.x, dy = center.y - view.bounds.height * layer.anchorPoint.y
    var t = CATransform3DMakeTranslation(dx, dy, 0)
    t = CATransform3DScale(t, s, s, 1)
    t = CATransform3DTranslate(t, -dx, -dy, 0)
    let animation = AnimationPolicy.app(pressed ? .interactiveSpring() : .spring(response: 0.2, dampingFraction: 0.3))
    LayerMotion.replace(layer, "transform", to: NSValue(caTransform3D: t), animation: animation)
  }
}

/// A strikethrough drawn across a text (Sidebar/Rows/SidebarRowSupport.swift's `AnimatedStrikethrough` and
/// ContentSupport.swift's `ContentAnimatedStrikethrough`): a 2 pt bar (r2) a point under the text's middle grows across it
/// from its start as the text fades to 50 %, easing over 0.2 s (after 0.2 s when it comes), and back.
@MainActor
final class Strikethrough {
  let bar = StillLayer()
  private var shown = false

  init() {
    bar.cornerRadius = 1
    bar.anchorPoint = CGPoint(x: 0, y: 0.5)
    bar.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
  }

  /// Across `text` (a label: 2 pt of its frame each side are padding), in `color`; the text at `baseOpacity` (half that
  /// while struck through). `textWidth`: the text's own width with that padding, where the label is wider than its text.
  func update(_ visible: Bool, over text: NSView, color: NSColor, baseOpacity: CGFloat = 1, appearance: NSAppearance,
              textWidth: CGFloat? = nil) {
    let width = max(0, (textWidth ?? text.frame.width) - 4)
    bar.backgroundColor = color.cgColor(in: appearance)
    bar.position = CGPoint(x: text.frame.minX + 2, y: text.frame.midY + 1)
    let target = CGRect(x: 0, y: 0, width: visible ? width : 0, height: 2)
    guard visible != shown else {
      if bar.animation(forKey: "dew.strike") == nil { bar.bounds = target }
      if text.layer?.animation(forKey: "dew.strike.fade") == nil { text.layer?.opacity = Float(baseOpacity * (visible ? 0.5 : 1)) }
      return
    }
    shown = visible
    let motion = AnimationPolicy.app.enabled
    let grow = CABasicAnimation(keyPath: "bounds.size.width")
    grow.fromValue = bar.presentation()?.bounds.width ?? bar.bounds.width
    grow.toValue = target.width
    // Eased in and out over 0.2 s, after a 0.2 s wait: the line and its wait at the app's length.
    grow.duration = motion ? Motion.duration(0.2) : 0
    grow.beginTime = motion && visible ? bar.convertTime(CACurrentMediaTime(), from: nil) + Motion.duration(0.2) : 0
    grow.fillMode = .backwards
    grow.timingFunction = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
    bar.bounds = target
    bar.add(grow, forKey: "dew.strike")
    if let layer = text.layer ?? { text.wantsLayer = true; return text.layer }() {
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
      fade.toValue = baseOpacity * (visible ? 0.5 : 1)
      fade.duration = grow.duration  // motion: follows the line (Motion.duration)
      fade.beginTime = grow.beginTime  // motion: follows the line
      fade.fillMode = .backwards
      fade.timingFunction = grow.timingFunction
      layer.opacity = Float(baseOpacity * (visible ? 0.5 : 1))
      layer.add(fade, forKey: "dew.strike.fade")
    }
  }
}
