import QuartzCore

/// The app's own layers: no implicit animation of their own. Core Animation's default action fades or moves a plain
/// layer's changed property over 0.25 s whatever Dew's "Enable animations" says and on no curve of Dew's: with
/// animations off the app's ⌘T and workspace switch still moved for 9 to 20 frames (a real profile). Every motion
/// of the app's is explicit (`LayerMotion`), and AppKit's own view animations come through the view, so nothing else is
/// lost. Use these wherever a `CALayer`, `CAShapeLayer` or `CAGradientLayer` would be made.
///
/// The class's default action is `NSNull`, not `nil`: `nil` only says "none here" and the search goes on to Core
/// Animation's own implicit action, so these layers still took it (a layer poller saw, on a theme switch, 0.25 s
/// `backgroundColor`, `strokeColor`, `fillColor`, `shadowColor`, `borderColor` and `contents` animations on `StillLayer`s and `StillShapeLayer`s in the Dew Agent panel, the sidebar, the agent pick bar and the
/// trouble cover, and `position`/`bounds` ones on a layout, which should change at once). An `NSNull` ends the search
/// with no action (CALayer.h, `-actionForKey:`). A layer's own `actions` and its delegate still come first, and
/// explicit animations (`add(_:forKey:)`) are untouched.
class StillLayer: CALayer {
  override class func defaultAction(forKey event: String) -> CAAction? { NSNull() }
}

class StillShapeLayer: CAShapeLayer {
  override class func defaultAction(forKey event: String) -> CAAction? { NSNull() }
}

class StillGradientLayer: CAGradientLayer {
  override class func defaultAction(forKey event: String) -> CAAction? { NSNull() }
}
