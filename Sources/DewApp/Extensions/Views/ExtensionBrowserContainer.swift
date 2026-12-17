import AppKit
import DewCore

/// A Chromium page's picture shown a second time, where the page was: a layer host of its own on the page's compositor
/// context (`CALayerHost`, which Chromium shows the page through in its view, with the context's id), under copies of
/// the layers between the page's view and it (their frames, flips and transforms as they were). Nothing is read back,
/// copied or drawn again: making it is a few layers, and the render server draws what Chromium draws (so it shows the
/// page as it is, wherever the page has gone). Nil for a view with no such host (another engine's, the mock's).
@MainActor final class ExtensionPageMirror {
  let layer: CALayer
  /// Its layer's name: a page's box takes out any layer so named when it shows a page again (`removeMirrors`).
  static let layerName = "dew.extensionPageMirror"

  init?(of view: NSView) {
    guard let root = view.layer, let hostClass = NSClassFromString("CALayerHost") as? CALayer.Type,
          let path = Self.path(to: hostClass, from: root), let host = path.last,
          let context = host.value(forKey: "contextId") as? NSNumber, context.uint32Value != 0 else { return nil }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    var top: CALayer?
    var parent: CALayer?
    for original in path {
      let copy = original === host ? hostClass.init() : CALayer()
      if original === host { copy.setValue(context, forKey: "contextId") }
      copy.anchorPoint = original.anchorPoint
      copy.bounds = original.bounds
      copy.position = original === root ? CGPoint(x: original.bounds.width * original.anchorPoint.x,
                                                  y: original.bounds.height * original.anchorPoint.y) : original.position
      copy.isGeometryFlipped = original.isGeometryFlipped
      copy.transform = original.transform
      copy.sublayerTransform = original.sublayerTransform
      copy.masksToBounds = original === root || original.masksToBounds
      copy.contentsScale = original.contentsScale
      if let parent { parent.addSublayer(copy) } else { top = copy }
      parent = copy
    }
    guard let top else { return nil }
    top.name = Self.layerName
    layer = top
  }

  /// Shows the mirror under the page where the page is now (its box in the side view), so it's there the moment the
  /// page moves elsewhere, before the side card draws again.
  func showUnderPage(_ view: NSView) {
    guard let place = view.superview?.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    place.insertSublayer(layer, at: 0)
    CATransaction.commit()
  }

  /// Takes out the mirrors shown in `layer` (a box showing a page again).
  static func removeMirrors(from layer: CALayer?) {
    layer?.sublayers?.filter { $0.name == layerName }.forEach { $0.removeFromSuperlayer() }
  }

  private static func path(to hostClass: AnyClass, from layer: CALayer) -> [CALayer]? {
    if layer.isKind(of: hostClass) { return [layer] }
    for sub in layer.sublayers ?? [] where !sub.isHidden {
      if let path = path(to: hostClass, from: sub) { return [layer] + path }
    }
    return nil
  }
}

/// Layer-clipped (Chromium's compositor layers are rounded too), with a choice of rounded corners.
final class ExtensionBrowserContainer: NSView {
  var cornerRadius: CGFloat = 8 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  var roundsTopCorners = true { didSet { if roundsTopCorners != oldValue { needsLayout = true } } }
  /// The page this container was last given.
  private(set) weak var shown: NSView?

  /// The container each page last went into.
  @MainActor private static let owners = NSMapTable<NSView, ExtensionBrowserContainer>.weakToWeakObjects()
  @MainActor static func owner(of view: NSView) -> ExtensionBrowserContainer? { owners.object(forKey: view) }

  /// Show `handle`'s page here (filling it) and own it.
  func take(_ handle: any BrowserHandle, focus: Bool) {
    ExtensionPageMirror.removeMirrors(from: layer)
    let view = handle.view
    // Another page the container showed (a side panel's page changing with the page in front) goes, and is no longer
    // this container's.
    subviews.filter { $0 !== view }.forEach {
      release($0)
      $0.removeFromSuperview()
    }
    view.removeFromSuperview()
    view.frame = bounds
    view.autoresizingMask = [.width, .height]
    addSubview(view)
    shown = view
    Self.owners.setObject(self, forKey: view)
    handle.setVisible(true)
    if focus { handle.focusContent() }
  }

  /// Taken down: its views go, and it no longer owns the page it showed.
  func tearDown() {
    subviews.forEach { $0.removeFromSuperview() }
    if let shown { release(shown) }
    shown = nil
  }

  private func release(_ page: NSView) {
    if Self.owner(of: page) === self { Self.owners.removeObject(forKey: page) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let layer else { return }
    layer.cornerRadius = cornerRadius
    layer.cornerCurve = .continuous
    // Corners are named in the layer's own coordinates: its bottom is max Y when it renders flipped.
    let flipped = layer.contentsAreFlipped()
    let bottom: CACornerMask = flipped ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    let top: CACornerMask = flipped ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    layer.maskedCorners = roundsTopCorners ? bottom.union(top) : bottom
  }
}
