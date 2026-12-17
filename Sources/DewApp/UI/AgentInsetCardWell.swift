import AppKit
import DewCore

/// A card inside another of Dew Agent's cards' glass (a worker's question dropping down under a job's row;
/// `AgentInsetCardWell`): carved in like a folder's card (`CardSlice`), never a second raised glass
/// on the first. The frame's highlight at 60 %, the same soft dark line just inside its top and left edges (black 13 %
/// light / 55 % dark, 3 pt, blurred 1.6, 0.6 right and 1.1 down) and the same thin light just inside its bottom edge
/// (white to 60 % light / 9 % dark); the page rows' corners.
@MainActor
final class AgentInsetCardWell: NSView {
  static var cornerRadius: CGFloat { Metrics.tabRowCornerRadius }

  private let app: AppState
  private let shape = StillShapeLayer()
  private let carve = StillLayer()
  private var carveKey: String?
  private let light = StillGradientLayer()
  private let lightMask = StillShapeLayer()
  private var observation: StateObservation?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    for l in [shape, carve, light, lightMask] as [CALayer] {
      l.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull(), "colors": NSNull(), "contents": NSNull()]
    }
    layer?.addSublayer(shape)
    layer?.addSublayer(carve)
    light.mask = lightMask
    lightMask.fillColor = nil
    lightMask.lineWidth = 0.75
    lightMask.strokeColor = NSColor.black.cgColor
    layer?.addSublayer(light)
    observation = StateObservation(value: { [weak app] in app?.palette.frameHighlight }, changed: { [weak self] _ in self?.needsLayout = true })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let r = min(Self.cornerRadius, bounds.height / 2)
    let path = Shapes.continuous(bounds, radius: r)
    shape.frame = bounds
    shape.path = path
    shape.fillColor = app.palette.frameHighlight.opacity(0.6).cgColor(in: appearance)
    // The carve, baked once a size (no Core Image filter at rest), cut to the shape.
    carve.frame = bounds
    let scale = window?.backingScaleFactor ?? 2
    let key = "\(bounds.size)|\(dark)|\(scale)"
    if key != carveKey {
      carveKey = key
      carve.contents = CardSlice.bakeCarve(size: bounds.size, scale: scale, outline: path, clip: path,
                                               ink: NSColor.black.withAlphaComponent(dark ? 0.55 : 0.13).cgColor)
      carve.contentsScale = scale
    }
    // The bottom light: a 0.75 pt line inside the edge (`strokeBorder`), from clear at the middle to white at the bottom.
    light.frame = bounds
    light.colors = [NSColor.white.withAlphaComponent(0).cgColor, NSColor.white.withAlphaComponent(dark ? 0.09 : 0.6).cgColor]
    light.startPoint = CGPoint(x: 0.5, y: 0.5)
    light.endPoint = CGPoint(x: 0.5, y: 1)
    lightMask.frame = bounds
    lightMask.path = Shapes.continuous(bounds.insetBy(dx: 0.375, dy: 0.375), radius: max(0, r - 0.375))
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    carveKey = nil
    needsLayout = true
  }
}
