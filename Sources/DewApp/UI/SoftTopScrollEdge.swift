import AppKit
import QuartzCore

/// A soft top edge on an `NSScrollView`: what scrolls under the list's top edge fades out, on every macOS. A plain
/// gradient mask on the scroll view's layer, its top `height` from clear to opaque, eased in over the first `height` of
/// scroll (none at rest, as Apple's soft edge) and set only while the list is scrolled, so a list at its top draws as
/// it did.
///
/// The same as the cheat sheet's own (`CheatSheet.updateTopEdge`), for the lists that came after it: the workspace
/// editor's icon picker.
@MainActor
final class SoftTopScrollEdge: NSObject {
  /// `SoftTopScrollEdge.height`.
  static let height: CGFloat = 16
  private weak var scroll: NSScrollView?
  private let mask = StillGradientLayer()
  /// How far the fade has come in, as last set on `mask`.
  private var shownFade: CGFloat = 0

  init(_ scroll: NSScrollView) {
    self.scroll = scroll
    super.init()
    // Top-down, as the cheat sheet's and the reports sheet's edges.
    mask.startPoint = CGPoint(x: 0.5, y: 0)
    mask.endPoint = CGPoint(x: 0.5, y: 1)
    mask.colors = [NSColor.black.withAlphaComponent(0).cgColor, NSColor.black.cgColor]
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                           object: scroll.contentView)
  }

  @objc private func scrolled() { update() }

  /// The mask for the list's scroll now; call after a layout too (the scroll view's size).
  func update() {
    guard let scroll, let layer = scroll.layer else { return }
    let fade = min(max(scroll.contentView.bounds.minY, 0), Self.height)
    let scrolled = fade > 0.01 && scroll.bounds.height > 0
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if scrolled {
      if mask.frame != scroll.bounds {
        mask.frame = scroll.bounds
        mask.locations = [0, NSNumber(value: Double(min(1, Self.height / scroll.bounds.height)))]
      }
      if fade != shownFade {
        shownFade = fade
        mask.colors = [NSColor.black.withAlphaComponent(1 - fade / Self.height).cgColor, NSColor.black.cgColor]
      }
      if layer.mask !== mask { layer.mask = mask }
    } else if layer.mask === mask {
      layer.mask = nil
    }
    CATransaction.commit()
  }
}
