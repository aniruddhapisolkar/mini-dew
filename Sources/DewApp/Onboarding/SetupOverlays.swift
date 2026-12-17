import AppKit
import CoreImage
import DewCore
import QuartzCore

// What a setup step puts beside the app preview (Onboarding/SetupPreviewOverlays.swift, in AppKit and Core Animation):
// the app in each look (Look's tiles, and the theme picker's) and the member card (Welcome). Lazy Search over the page
// and macOS's default-browser prompt are the app picture's own (`SetupAppPreview`).

/// The app, small and real, in one look (SetupPreviewOverlays.swift's `SetupLookThumbnail`, in AppKit; Look's tiles, and
/// Settings › General › Theme's): the preview at about a quarter of its size (0.29 at 130 pt), its sidebar (what the
/// look changes) with its favorites and title, the page's top and its search bar; no rows, so nothing is cut in half. A
/// 130 × 69 window (the height follows the width) with r6 continuous corners, on white 96.5 % (15 % dark) or the Custom
/// theme's own frame, the look's tint over it, a 1 pt edge (black 10 % / white 14 %) and a soft shadow (black 10 %, r3,
/// 1 down). System: split down the sidebar's middle (35 %), light on the left, dark on the right. The window is the app
/// picture's own (`PreviewWindow`, drawn from its top left at the scale).
@MainActor
final class SetupLookThumbnail: SetupDecor {
  /// Magic's tint when there's no page color to take (the setup, Settings): a violet.
  static let defaultMagicTint = NSColor(srgbRed: 0.36, green: 0.13, blue: 1.0, alpha: 1)

  private let app: AppState
  let look: ColorSchemeSetting
  var spec: SetupPreviewSpec { didSet { if spec != oldValue { needsLayout = true } } }
  /// Magic's tint (the page's color).
  var magicTint: NSColor { didSet { needsLayout = true } }
  /// The picture's width (the setup's tiles: 130 pt); the height and the app's scale follow.
  let width: CGFloat
  private var windows: [SetupThumbWindow] = []
  private let splitMask = SetupLayers.quiet(StillLayer())
  private var observation: StateObservation?
  /// The Custom theme as `observation` last read it (layout draws this, never the palette).
  private var customTheme: CustomTheme

  /// `customTheme`: Custom's colors to show instead of the person's own (Dew Agent's card shows a change's before and
  /// after); the picture then doesn't follow the palette.
  init(app: AppState, look: ColorSchemeSetting, spec: SetupPreviewSpec, magicTint: NSColor, width: CGFloat = 130,
       customTheme fixed: CustomTheme? = nil) {
    self.app = app
    self.look = look
    self.spec = spec
    self.magicTint = magicTint
    self.width = width
    customTheme = fixed ?? app.preferences.customTheme
    super.init(frame: .zero)
    for _ in 0..<(look == .system ? 2 : 1) {
      let window = SetupThumbWindow(app: app, width: width)
      addSubview(window)
      windows.append(window)
    }
    splitMask.backgroundColor = NSColor.black.cgColor
    if look == .system { windows[1].layer?.mask = splitMask }
    if look == .custom, fixed == nil {
      observation = StateObservation(value: { [weak app] in app?.preferences.customTheme }, changed: { [weak self, weak app] _ in
        guard let self, let app else { return }
        self.customTheme = app.preferences.customTheme
        self.needsLayout = true
      })
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var intrinsicContentSize: NSSize { NSSize(width: width, height: width * 69 / 130) }

  override func layout() {
    super.layout()
    let dark = isDark
    for window in windows { window.frame = bounds }
    switch look {
    case .magic:
      windows[0].show(spec: spec, dark: dark, tint: magicTint.opacity(dark ? 0.3 : 0.26), fill: .plain)
    case .custom:
      // The Custom theme's own frame (its gradient and grain) round the little app, in its appearance.
      let theme = customTheme
      let themeDark = theme.appearance == .auto ? dark : theme.appearance == .dark
      windows[0].show(spec: spec, dark: themeDark, tint: nil, fill: .custom(theme))
    case .light:
      windows[0].show(spec: spec, dark: false, tint: nil, fill: .plain)
    case .dark:
      windows[0].show(spec: spec, dark: true, tint: nil, fill: .plain)
    case .system:
      windows[0].show(spec: spec, dark: false, tint: nil, fill: .plain)
      // Split down the sidebar's middle, so each half shows a real half sidebar.
      windows[1].show(spec: spec, dark: true, tint: nil, fill: .plain)
      splitMask.frame = CGRect(x: bounds.width * 0.35, y: 0, width: bounds.width * 0.65, height: bounds.height)
    }
  }
}

/// One little window of a look's thumbnail: its fill and the look's tint over it, the app's window (`PreviewWindow`)
/// at its scale in its appearance, clipped to r6 (scaled), its edge and its shadow.
@MainActor
private final class SetupThumbWindow: SetupDecor {
  enum Fill { case plain, custom(CustomTheme) }

  private let app: AppState
  private let width: CGFloat
  private let glowShadow = SetupLayers.quiet(StillLayer())
  private let clip = SetupDecor()
  private let base = SetupLayers.quiet(StillLayer())
  private let gradient = SetupLayers.quiet(StillGradientLayer())
  private let tintLayer = SetupLayers.quiet(StillLayer())
  /// The Custom theme's grain over its gradient (`CustomThemeSwatch`: `ThemeGrain().opacity(theme.grainOpacity)`, the tile at
  /// 2×, tiled).
  private let grainLayer = SetupLayers.quiet(StillLayer())
  /// The tile repeated over `size` at the screen's `scale`, one tile pixel to one screen pixel at 2×, nearest-neighbor
  /// so the specks stay crisp.
  private static func tiledGrain(size: CGSize, scale: CGFloat) -> CGImage? {
    guard let tile = ThemeGrain.tile, size.width > 0, size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .none
    let side = CGFloat(tile.width) / 2 * scale
    context.draw(tile, in: CGRect(x: 0, y: 0, width: side, height: side), byTiling: true)
    return context.makeImage()
  }

  private let edge = SetupLayers.quiet(StillShapeLayer())
  private var preview: PreviewWindow?

  init(app: AppState, width: CGFloat) {
    self.app = app
    self.width = width
    super.init(frame: .zero)
    glowShadow.shadowColor = NSColor.black.cgColor
    glowShadow.shadowOpacity = 0.1
    glowShadow.shadowRadius = 3
    layer?.addSublayer(glowShadow)
    glowShadow.shadowOffset = Shadow.offset(down: 1, for: glowShadow)
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    clip.layer?.addSublayer(base)
    gradient.startPoint = CGPoint(x: 0, y: 0)
    gradient.endPoint = CGPoint(x: 1, y: 1)
    clip.layer?.addSublayer(gradient)
    clip.layer?.addSublayer(grainLayer)
    clip.layer?.addSublayer(tintLayer)
    addSubview(clip)
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// The window in `dark` or light, the look's `tint` over its fill.
  func show(spec: SetupPreviewSpec, dark: Bool, tint: NSColor?, fill: Fill) {
    let radius = 6 * width / 130
    let scale: CGFloat = 0.29 * width / 130
    let shape = Shapes.continuous(bounds, radius: radius)
    glowShadow.frame = bounds
    glowShadow.shadowPath = shape
    clip.frame = bounds
    clip.layer?.cornerRadius = radius
    base.frame = clip.bounds
    gradient.frame = clip.bounds
    switch fill {
    case .plain:
      base.isHidden = false
      gradient.isHidden = true
      grainLayer.isHidden = true
      base.backgroundColor = NSColor(white: dark ? 0.15 : 0.965, alpha: 1).cgColor
    case .custom(let theme):
      base.isHidden = true
      gradient.isHidden = false
      let colors = (theme.frameGradient(dark: dark) ?? [theme.frameColor(dark: dark)]).map { NSColor.theme($0).cgColor }
      gradient.colors = colors.count > 1 ? colors : colors + colors
      grainLayer.frame = clip.bounds
      grainLayer.isHidden = theme.grain <= 0
      let scale = window?.backingScaleFactor ?? 2
      grainLayer.contents = theme.grain > 0 ? Self.tiledGrain(size: clip.bounds.size, scale: scale) : nil
      grainLayer.contentsScale = scale
      grainLayer.opacity = Float(theme.grainOpacity)
    }
    tintLayer.frame = clip.bounds
    tintLayer.isHidden = tint == nil
    if let tint { tintLayer.backgroundColor = tint.cgColor(in: NSAppearance(named: dark ? .darkAqua : .aqua) ?? effectiveAppearance) }
    var shown = spec
    shown.frameTint = tint.map { SetupPreviewColor($0) }
    // The window takes the face's theme (`shown.customTheme`, none for plain). Personal's window shows its theme's new
    // page (plain peach by default), the others the day's; left as the step's, Personal would show the day's cloud
    // picture.
    switch fill {
    case .plain: shown.customTheme = nil
    case .custom(let theme): shown.customTheme = theme
    }
    shown.highlights = []
    shown.overlay = nil
    shown.toast = nil
    shown.items = []
    shown.pageVeil = 0
    let size = SetupPreviewSpec.windowSize
    let frame = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
    let picture: PreviewWindow
    if let preview {
      picture = preview
      if picture.spec != shown { picture.spec = shown }
    } else {
      picture = PreviewWindow(app: app, spec: shown)
      clip.addSubview(picture)
      preview = picture
    }
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    if picture.appearance?.name != appearance?.name { picture.appearance = appearance }
    picture.scale = scale
    picture.frame = frame
    edge.frame = bounds
    edge.path = SetupLayers.border(bounds, radius: radius, lineWidth: 1)
    edge.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.1)).cgColor
  }
}
