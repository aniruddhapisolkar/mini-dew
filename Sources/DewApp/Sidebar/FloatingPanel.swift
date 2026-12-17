import AppKit
import DewCore

/// The floating sidebar panel's ground (LiquidGlass.swift's `FloatingSidebarBackground`, in AppKit): on the glass frame,
/// the frame color at the frame's glass fill in Liquid Glass; else the frame color; either way in the window's corner
/// style, with a 1 pt primary 5 % line just inside the edge; a Custom theme's gradient and grain in the frame color
/// (`ThemeFrameFill`). Takes the panel's clicks (`contentShape`).
@MainActor
final class FloatingPanel: NSView {
  private let app: AppState
  private var glass: NSView?
  private let fill = GlassFillView()
  private let outline = StillShapeLayer()
  private var observation: StateObservation?
  var cornerRadius: CGFloat = 16 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
  /// The frame's own picture laid under the panel (`MaxGlassFrameUnderlay`), its glass clear over it: one sheet with the
  /// frame beside it, nothing of the page under it reading through. The top strip's panel (revealed from the top edge it
  /// looks as it does docked); off, the panel's glass is live over what's under it (the floating sidebar).
  var showsFramePicture = false {
    didSet {
      guard showsFramePicture != oldValue else { return }
      if showsFramePicture, underlay == nil {
        let view = MaxGlassFrameUnderlay()
        view.onShowingChange = { [weak self] _ in self?.sync() }
        underlay = view
      }
      underlay?.active = showsFramePicture
      sync()
    }
  }
  private var underlay: MaxGlassFrameUnderlay?

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    fill.wantsLayer = true
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.actions = ["path": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    observation = StateObservation(read: { [weak self] in
      _ = self?.app.palette.glassFrame
      _ = self?.app.palette.background
      _ = self?.app.palette.frameGradient
      _ = self?.app.palette.frameGrain
    }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  /// The glass (or not) and the frame color, set from the palette here (from the observation), not in layout: `layout()`
  /// lays out only frames.
  private func sync() {
    let appearance = effectiveAppearance
    let palette = app.palette
    var onGlass = false
    if palette.glassFrame {
      onGlass = true
      if !(glass is GlassView) {
        let view = GlassView()
        fill.removeFromSuperview()
        view.contentView = fill
        addSubview(view, positioned: .below, relativeTo: nil)
        glass = view
      }
    } else {
      glass?.removeFromSuperview()
      glass = nil
      if fill.superview !== self { addSubview(fill, positioned: .below, relativeTo: nil) }
    }
    // The frame's picture under everything; the glass clear over it while it shows (`MaxGlassFrameUnderlay.canShow`).
    // Over it the fill is the underlay's tint (below), not the fill view's.
    let overPicture = showsFramePicture && (underlay?.isShowing ?? false) && MaxGlassFrameUnderlay.canShow(in: window)
    if let underlay {
      if showsFramePicture {
        if underlay.superview !== self || subviews.first !== underlay { addSubview(underlay, positioned: .below, relativeTo: nil) }
      } else {
        underlay.removeFromSuperview()
      }
    }
    if #available(macOS 26, *), let view = glass as? GlassView {
      view.overDesktop = overPicture
    }
    // On glass: the frame color opaque, the whole fill (`ThemeFrameFill`) faded as one picture, clipped to the shape
    // (the fill view's opacity), plain color or not: the opacity in the color instead puts every dark and private
    // floating panel a level off.
    let glassFill = palette.frameGlassFillOpacity(dark: ColorMath.isDark(appearance))
    let fillOpacity = overPicture ? 0 : onGlass ? glassFill : 1
    fill.layer?.backgroundColor = palette.background.cgColor(in: appearance)
    fill.alphaValue = fillOpacity
    // Over the picture the frame's glass fill is the underlay's tint, inside its cut (as the workspace row's,
    // `MaxGlassFrameUnderlay.tint`): the picture alone read lighter than the frame beside it.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    underlay?.tint.backgroundColor = overPicture ? palette.background.cgColor(in: appearance).copy(alpha: CGFloat(glassFill)) : nil
    CATransaction.commit()
    // The gradient and grain (they resize with the fill's layer).
    ThemeFrameFill.apply(palette, to: fill.layer, appearance: appearance)
    needsLayout = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    if let view = glass as? GlassView {
      view.frame = bounds
      view.cornerRadius = cornerRadius
      fill.frame = view.bounds
    } else {
      fill.frame = bounds
    }
    if let underlay, underlay.superview === self {
      underlay.frame = bounds
      underlay.setShape(Shapes.continuous(bounds, radius: cornerRadius))
    }
    fill.layer?.cornerRadius = cornerRadius
    fill.layer?.cornerCurve = WindowCorners.layerCurve
    fill.layer?.masksToBounds = true
    // The theme's gradient and grain (set by `sync`) fill the fill's new bounds.
    if let host = fill.layer { ThemeFrameFill.fit(host) }
    if outline.superlayer == nil { layer?.addSublayer(outline) }
    outline.zPosition = 5
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: max(0, cornerRadius - 0.5))
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: appearance)
  }

  /// Its outline shown or faded out (the panel docking in place: it becomes the frame's own ground).
  func setOutlineShown(_ shown: Bool, animation: Animation?) {
    LayerMotion.set(outline, "opacity", to: shown ? 1 : 0, animation: animation)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    sync()
  }

  // The panel takes its clicks (nothing falls through to the page under it).
  // Pointer action: none — the panel takes its clicks
  override func mouseDown(with event: NSEvent) {}
}
