import AppKit

/// A layer shadow's offset with `y` pointing DOWN the screen, wherever the layer sits.
///
/// `CALayer.shadowOffset` is in the layer's own space, whose y runs up or down by where the layer sits in AppKit's
/// tree. Measured (9 placements: a view's own layer and plain sublayers, flipped and unflipped views in each
/// other, a geometry-flipped plain layer between): a positive height draws DOWN exactly when the layer's
/// `contentsAreFlipped()` is true, and this helper gives the same answer in all 9, read before the window and in it.
/// Signs guessed per screen (`isFlipped ? -2 : 2`, a literal −3 on a flipped view's layer) or `contentsAreFlipped()`
/// read on a layer not yet in its view tree drew shadows UP under a flipped view: the app's panels and cards darker
/// over their top edge, lighter under it.
///
/// It reads the view tree: the nearest view up the layer's tree flips it (a view's own layer runs as the view's
/// `isFlipped`), and each plain layer on the way with `isGeometryFlipped` (the layer itself included) turns it once
/// more. A layer in no view yet (a sublayer not added) is taken as unflipped and looked at again on the next turn of
/// the run loop; still, set its shadow once it's added.
@MainActor
enum Shadow {
  /// The `shadowOffset` that puts `layer`'s shadow `down` points down the screen and `dx` to the right.
  static func offset(down: CGFloat, dx: CGFloat = 0, for layer: CALayer) -> CGSize {
    let offset = CGSize(width: dx, height: runsDown(layer) ? down : -down)
    if view(of: layer) == nil {
      // Not in a view's tree yet (set before `addSublayer`): taken as unflipped now, and looked at again on the next
      // turn of the run loop, once the caller has added it, unless something set another offset meanwhile.
      DispatchQueue.main.async { [weak layer] in
        guard let layer, layer.shadowOffset == offset, view(of: layer) != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.shadowOffset = CGSize(width: dx, height: runsDown(layer) ? down : -down)
        CATransaction.commit()
      }
    }
    return offset
  }

  /// The view whose layer `layer` is or sits under, if any.
  private static func view(of layer: CALayer) -> NSView? {
    var current: CALayer? = layer
    while let l = current {
      if let view = l.delegate as? NSView, view.layer === l { return view }
      current = l.superlayer
    }
    return nil
  }

  /// `offset(down:dx:for:)` for a view's layer that may not be made yet (`layer?.shadowOffset`): zero then.
  static func offset(down: CGFloat, dx: CGFloat = 0, for layer: CALayer?) -> CGSize {
    layer.map { offset(down: down, dx: dx, for: $0) } ?? .zero
  }

  /// Sets `layer.shadowOffset` to `offset(down:dx:for:)`.
  static func setOffset(down: CGFloat, dx: CGFloat = 0, on layer: CALayer) {
    layer.shadowOffset = offset(down: down, dx: dx, for: layer)
  }

  /// Whether `layer`'s own space runs down the screen (a positive height is down), as `contentsAreFlipped()` says in a
  /// window.
  static func runsDown(_ layer: CALayer) -> Bool {
    var flips = false
    var current: CALayer? = layer
    while let l = current {
      if let view = l.delegate as? NSView, view.layer === l {
        return view.isFlipped != flips
      }
      if l.isGeometryFlipped { flips.toggle() }
      current = l.superlayer
    }
    return flips
  }
}
