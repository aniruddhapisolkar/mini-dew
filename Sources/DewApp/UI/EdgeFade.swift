import AppKit
import DewCore
import QuartzCore

/// Reduce Motion's way for a view that otherwise slides in from past the window's edge and back out (the sidebar, the
/// strip): it crossfades where it shows (design rule M7). Coming in, it's at its place at once and fades in; going, it
/// fades out where it shows, then goes to its place past the edge, whole again, in one transaction, so nothing moves on
/// screen. Turned back midway, it fades back from where it is. Only the view's layer's opacity changes.
@MainActor
final class EdgeFade {
  /// Fading out: where it goes once clear.
  private(set) var away: CGRect?
  /// Each fade: a fade out ends only if nothing came after it.
  private var generation = 0

  /// Places `view` at `frame` on the crossfade `fade`: `shown` is whether it shows after this change, `wasShown` whether
  /// it showed before. `gone` runs once a fade out has put it at `frame` (not when it was turned back first).
  func move(_ view: NSView, to frame: CGRect, shown: Bool, wasShown: Bool, fade: Animation, gone: (() -> Void)? = nil) {
    guard let layer = view.layer else { return view.frame = frame }
    if shown {
      let fadingOut = away != nil
      away = nil
      generation &+= 1
      LayerMotion.set(view, frame: frame, animation: nil)
      guard !wasShown || fadingOut else { return }
      // From clear when it comes from past the edge; from where it shows when a fade out is turned back.
      if !fadingOut { LayerMotion.set(layer, "opacity", to: 0, animation: nil) }
      LayerMotion.set(layer, "opacity", to: 1, animation: fade)
      return
    }
    guard wasShown || away != nil else { return LayerMotion.set(view, frame: frame, animation: nil) }
    // Still fading out: it ends at the new place.
    guard away == nil else {
      away = frame
      return
    }
    away = frame
    generation &+= 1
    let turn = generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self, weak view] in
      MainActor.assumeIsolated {
        guard let self, let view, self.generation == turn, self.end(view) else { return }
        gone?()
      }
    }
    LayerMotion.set(layer, "opacity", to: 0, animation: fade)
    CATransaction.commit()
  }

  /// Ends a fade out now (its own end, or a move that isn't a crossfade): the view at its place past the edge, whole.
  /// False when none was under way.
  @discardableResult
  func end(_ view: NSView) -> Bool {
    guard let to = away else { return false }
    away = nil
    generation &+= 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let layer = view.layer { LayerMotion.set(layer, "opacity", to: 1, animation: nil) }
    LayerMotion.set(view, frame: to, animation: nil)
    CATransaction.commit()
    return true
  }
}
