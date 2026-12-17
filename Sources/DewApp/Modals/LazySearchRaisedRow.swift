import AppKit
import DewCore

/// Lazy Search's highlighted row (LazySearchRowViews.swift's `LazySearchHighlight` without a tint,
/// `LazySearchRaisedRow`): a raised glass key, a step up from the panel it sits on. Our glass, live over the panel's
/// (glass on glass, not clear over the desktop), also in full screen (the panel's own rule, `PanelGlass`), filled with
/// the theme's tint: in light at 0.92, in dark lifted 10 levels at the frame's fill, incognito its ink glass. Under it a
/// key's bottom (`KeyEdge`), over it the page rows' emboss (`Emboss`), its light full white in light (a neutral face:
/// the rows' 55 % read as nothing). Every highlighted row of the bar wears it (pages, History, Hindsight's passages, the
/// answer) and the recent pages switcher's.
///
/// A background: its layer sits under the layers the row adds to itself (`zPosition` -1, as `EmbossedCard`), the
/// pointer goes through it, and its shadow and the key's side reach past its bounds (nothing clips them).
@MainActor
final class LazySearchRaisedRow: NSView {
  static let cornerRadius: CGFloat = 8

  private let app: AppState
  private let fill = GlassFillView()
  private let glass = GlassView()
  /// On a New Page's own search (`backgroundOverride`): the card's tint one step up, no glass of its own.
  private let plain = StillShapeLayer()
  private let emboss = Emboss()
  private let keyEdge = KeyEdge()
  /// The palette's part of the look, kept from its observation: `layout()` reads only this.
  private struct Shown: Equatable {
    var background = NSColor.clear
    var incognito = false
    init() {}
    @MainActor init(_ palette: Palette) {
      background = palette.background
      incognito = palette.incognito
    }
  }
  private var shown: Shown
  private var observation: StateObservation?
  /// On a New Page's own search: the glass's tint (`LazySearch.embeddedRowBackground`). The key is then that glass one
  /// level up, never a plate: the tint again over the card's glass at `NewPageSearchContrast.raisedStep` (dark lifted
  /// 10 levels), so the picture still shows through it, with the emboss and the key's bottom as everywhere (design rule
  /// G14). Its text holds design rule C10 on exactly that (`NewPageSearchContrast.raisedSurfaces`, the gate).
  var backgroundOverride: NSColor? { didSet { if backgroundOverride != oldValue { needsLayout = true } } }

  init(app: AppState) {
    self.app = app
    shown = Shown(app.palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.zPosition = -1
    plain.actions = ["path": NSNull(), "fillColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
    // Under the face: the emboss's shadow, then the key's side (`.keyEdge` inside `.embossed`). A subview's layer is drawn
    // over the layers added to its superview's own layer, so these lie under the glass as they are.
    layer?.addSublayer(emboss.shadow)
    layer?.addSublayer(keyEdge.side)
    layer?.addSublayer(plain)
    // Over the face: the pressed foot, then the emboss's light, over the glass's layer too.
    keyEdge.foot.zPosition = 1
    emboss.light.zPosition = 2
    layer?.addSublayer(keyEdge.foot)
    layer?.addSublayer(emboss.light)
    fill.wantsLayer = true
    // Live over the panel's glass, never clear over the desktop (glass on glass).
    glass.overDesktop = false
    glass.contentView = fill
    addSubview(glass)
    observation = StateObservation(value: { [weak self] in self.map { Shown($0.app.palette) } ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = Shown(self.app.palette)
      self.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func accessibilityChildren() -> [Any]? { [] }
  override func isAccessibilityElement() -> Bool { false }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    var view = superview
    while let current = view, !(current is LazySearch) { view = current.superview }
    backgroundOverride = (view as? LazySearch)?.embeddedRowBackground
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The face's tint and its opacity in the glass (`LazySearchRaisedRow`'s `FrameGlass(fill:fillOpacity:)`).
  static func face(background: NSColor, incognito: Bool, dark: Bool) -> (color: NSColor, opacity: Double) {
    let color = dark && !incognito ? background.lighten(by: 10, invertInDarkMode: false) : background
    let opacity = incognito ? InkGlass.glassFillOpacity : dark ? Palette.glassFillOpacity(dark: true) : 0.92
    return (color, opacity)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let scale = window?.backingScaleFactor ?? 2
    let radius = min(Self.cornerRadius, bounds.height / 2)
    glass.isHidden = backgroundOverride != nil
    if let override = backgroundOverride {
      // On the New Page's glass: the card's tint one step up, see-through (no live glass of its own: the card's frost
      // under it is the glass).
      plain.isHidden = false
      plain.frame = bounds
      plain.path = Shapes.continuous(bounds, radius: radius)
      let face = Self.face(background: override, incognito: false, dark: dark)
      plain.fillColor = face.color.opacity(NewPageSearchContrast.raisedStep).cgColor(in: appearance)
    } else {
      glass.frame = bounds
      glass.cornerRadius = radius
      fill.frame = glass.bounds
      let face = Self.face(background: shown.background, incognito: shown.incognito, dark: dark)
      // The opacity in the color, not on the view.
      fill.layer?.backgroundColor = face.color.opacity(face.opacity).cgColor(in: appearance)
      fill.alphaValue = 1
      plain.isHidden = true
    }
    keyEdge.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: true, scale: scale)
    emboss.update(rect: bounds, cornerRadius: radius, dark: dark, isOn: true, scale: scale, peak: dark ? nil : 1)
  }
}

extension LazySearchRaisedRow {
  /// Shows the raised key on `frame` in `host` while `on`, making it the first time a row is highlighted: rows never
  /// highlighted carry no glass.
  static func place(_ raised: inout LazySearchRaisedRow?, in host: NSView, app: AppState?, frame: CGRect, on: Bool) {
    if on, raised == nil, let app {
      let view = LazySearchRaisedRow(app: app)
      host.addSubview(view, positioned: .below, relativeTo: nil)
      raised = view
    }
    guard let raised else { return }
    if raised.isHidden == on { raised.isHidden = !on }
    if on, raised.frame != frame { raised.frame = frame }
  }
}
