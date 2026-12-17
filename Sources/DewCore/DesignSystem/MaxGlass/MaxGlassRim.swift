// Max glass's small pieces: `NSWindow.addChildPanel`, `MaxGlassRimView`
// and `MaxGlassRimOverlay`.
import AppKit

public extension NSWindow {
  /// `addChildWindow`, then tells the child's glass at once that it has an owner (`MaxGlassKeyLook.ownerDidChange`), so
  /// its first frame already has its owner's key look.
  func addChildPanel(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
    addChildWindow(child, ordered: place)
    NotificationCenter.default.post(name: MaxGlassKeyLook.ownerDidChange, object: child)
  }

  /// `removeChildWindow`, then tells the child's glass it has no owner now, so it stops following this window's key and
  /// main changes (a popover's window kept for the next one).
  func removeChildPanel(_ child: NSWindow) {
    removeChildWindow(child)
    NotificationCenter.default.post(name: MaxGlassKeyLook.ownerDidChange, object: child)
  }
}

/// The thin edge line on a small glass, as Apple's has (`MaxGlassRim`: the tooltips, a page's hover card, a folder peek), over the
/// glass's fill so the fill can't wash it out: the app's `MaxGlassRimOverlay`. A view the glass's size, laid over it
/// (above the glass view, so the fill view's alpha never dims it), that strokes `shape` two device pixels wide and keeps
/// the inner half, one device pixel on the shape's edge at any scale. Static: drawn again only when its size, look,
/// scale or the backdrop (⌃⌥⌘G) changes. In the lab, none over Apple's glass, which draws its own, nor in the other arms.
@MainActor
public final class MaxGlassRimView: NSView {
  /// The glass's outline in this view's bounds (top-left, as the app's flipped views draw it). nil: no line.
  public var shape: ((CGRect) -> CGPath)? { didSet { shapeChanged = true; needsLayout = true } }
  private var shapeChanged = true
  private struct LaidOut: Equatable {
    var bounds: CGRect
    var scale: CGFloat
    var dark: Bool
    var drawn: Bool
  }
  private var laidOut: LaidOut?

  private let line = CAShapeLayer()
  private let clip = CAShapeLayer()
  /// Whether the rim shows, read from the observable backdrop only in init and on a backdrop change, never in
  /// `layout()`.
  private var drawn = MaxGlassRim.drawn(mode: MaxGlass.mode, backdrop: MaxGlassBackdrop.shared.backdrop)

  public override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    let still: [String: CAAction] = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "hidden": NSNull(),
                                     "bounds": NSNull(), "position": NSNull()]
    line.actions = still
    clip.actions = still
    line.fillColor = nil
    line.mask = clip
    layer?.addSublayer(line)
    // A selector observer: the notification center drops it when the view goes.
    NotificationCenter.default.addObserver(self, selector: #selector(backdropChanged), name: MaxGlassBackdrop.didChange,
                                           object: nil)
  }

  @available(*, unavailable) public required init?(coder: NSCoder) { fatalError() }

  public override var isFlipped: Bool { true }
  public override func hitTest(_ point: NSPoint) -> NSView? { nil }
  public override func isAccessibilityElement() -> Bool { false }

  @objc private func backdropChanged() {
    drawn = MaxGlassRim.drawn(mode: MaxGlass.mode, backdrop: MaxGlassBackdrop.shared.backdrop)
    needsLayout = true
  }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  public override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  public override func layout() {
    super.layout()
    let hasShape = shape != nil
    guard drawn, hasShape, bounds.width > 0, bounds.height > 0 else {
      if !line.isHidden || laidOut?.drawn != false {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.isHidden = true
        CATransaction.commit()
        laidOut = LaidOut(bounds: bounds, scale: 0, dark: false, drawn: false)
      }
      shapeChanged = false
      return
    }
    let scale = window?.backingScaleFactor ?? 2
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let key = LaidOut(bounds: bounds, scale: scale, dark: dark, drawn: true)
    guard shapeChanged || laidOut != key else { return }
    let geometryChanged = shapeChanged || laidOut?.bounds != bounds || laidOut?.drawn != true
    let strokeChanged = laidOut?.dark != dark || laidOut?.drawn != true
    let widthChanged = laidOut?.scale != scale || laidOut?.drawn != true
    shapeChanged = false
    laidOut = key
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    line.isHidden = false
    if geometryChanged, let shape {
      let path = shape(bounds)
      line.frame = bounds
      clip.frame = bounds
      line.path = path
      clip.path = path
    }
    if widthChanged { line.lineWidth = MaxGlassRim.lineWidth(displayScale: scale) }
    if strokeChanged {
      let (white, alpha) = MaxGlassRim.color(dark: dark)
      line.strokeColor = CGColor(gray: white, alpha: alpha)
    }
  }
}

public extension MaxGlassRimView {
  /// `MaxGlassRim.drawn` now (internal to DewCore), for the app's module: our glass's rim and Increase Contrast's edge
  /// draw on our own glass only (always in the product; in the lab not over Apple's).
  static var drawsNow: Bool { MaxGlassRim.drawn(mode: MaxGlass.mode, backdrop: MaxGlassBackdrop.shared.backdrop) }
}
