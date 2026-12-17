import AppKit
import DewCore

/// The window's frame behind the cards: Apple's Liquid Glass (regular) in the window's corners with the theme's frame
/// color inside it at `frameGlassFillOpacity` (macOS 26+, not in full screen), else the solid frame color
/// (docs/app-ui.md).
///
/// In Magic + focus mode with the chrome hidden (`focusGlass`), it fades (slowSmooth) to the accent at 35 % in Liquid
/// Glass: on the glass frame the frame color fades out under it; on a solid frame the glass comes in behind the color
/// as it fades. A Custom theme's gradient and grain are in the frame color, in the glass or solid (`ThemeFrameFill`).
///
/// `DEW_BARE=1` in the environment: no glass, the frame's color solid (the gap between bare and glass is AppKit
/// glass's cost). A measuring switch only.
@MainActor
final class FrameBackground: NSView {
  private let app: AppState
  private let fill = GlassFillView()
  private var glass: NSView?
  /// The accent at 35 % over the frame color, inside the glass frame (focus glass).
  private let accent = StillLayer()
  /// The glass frame's content: the frame color and the accent over it. It and the fills are `GlassFillView`s: on a
  /// theme switch they change at once, with no 0.6 s crossfade of the glass's.
  private let glassContent = GlassFillView()
  /// A solid frame's focus glass, behind the color.
  private var focusGlassView: NSView?
  private let focusAccent = GlassFillView()
  private var focusGlass = false
  private var motion: Animation?
  /// The change's own animation (RootView's transaction): a solid frame's focus glass has no `animationWrapper` of its
  /// own, so it comes and goes on that (fastSnap when the sidebar or top bar brings it, none for a theme pick).
  private var glassMotion: Animation?
  /// `focusGlass` changed since the last layout: only then is a faded-out glass's removal timed (a later layout pass, with
  /// no motion, removed it at once, mid-fade).
  private var glassChanged = false
  private var observation: StateObservation?

  /// The palette's frame, read in its observation: `layout()` reads only this.
  struct Look: Equatable {
    var glassFrame = false
    var background: NSColor = .windowBackgroundColor
    var accent: NSColor = .accentMain
    /// `frameGlassFillOpacity(dark:)`, light and dark (incognito's and a bold Custom theme's boost in it).
    var lightFill = 0.65
    var darkFill = 0.85
    var gradient: [NSColor]?
    var grain: Double = 0

    init() {}

    @MainActor init(_ palette: Palette) {
      glassFrame = palette.glassFrame
      background = palette.background
      accent = palette.accent
      lightFill = palette.frameGlassFillOpacity(dark: false)
      darkFill = palette.frameGlassFillOpacity(dark: true)
      gradient = palette.frameGradient
      grain = palette.frameGrain
    }
  }

  private var look = Look()

  init(app: AppState) {
    self.app = app
    super.init(frame: .zero)
    wantsLayer = true
    fill.wantsLayer = true
    accent.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull()]
    accent.opacity = 0
    focusAccent.wantsLayer = true
    glassContent.wantsLayer = true
    glassContent.layer?.addSublayer(accent)
    look = Look(app.palette)
    observation = StateObservation(value: { [weak self] in self.map { Look($0.app.palette) } ?? Look() }, onChange: { [weak self] next, _ in
      guard let self else { return }
      self.look = next
      self.arrange()
      self.needsLayout = true
    })
    arrange()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  private var cornerRadius: CGFloat = 16
  private static let bare = ProcessInfo.processInfo.environment["DEW_BARE"] == "1"

  func update(windowCornerRadius: CGFloat, focusGlass: Bool, motion: Animation?) {
    // Laid out again only for a change: the root calls this on each of its layouts.
    let changed = cornerRadius != windowCornerRadius || focusGlass != self.focusGlass || bounds.size != laidSize
    cornerRadius = windowCornerRadius
    if focusGlass != self.focusGlass {
      self.focusGlass = focusGlass
      // `animationWrapper(.slowSmooth, value: focusGlass)`.
      self.motion = AnimationPolicy.app(.slowSmooth)
      glassMotion = motion
      glassChanged = true
    }
    if changed { needsLayout = true }
  }

  private var hasThemeFrameFill = false

  /// The glass frame or the solid one (`look.glassFrame`), and the Custom theme's gradient and grain in the frame color
  /// (`ThemeFrameFill`, which reads the palette): on a change of the palette or the appearance, not in layout.
  private func arrange() {
    if look.glassFrame, !Self.bare {
      if !(glass is GlassView) {
        glass?.removeFromSuperview()
        fill.removeFromSuperview()
        let glassView = GlassView()
        glassView.overDesktop = true   // the frame sits right on the desktop
        glassView.clipsContent = false   // the fill and accent aren't cut to the glass's shape
        glassContent.addSubview(fill)
        glassView.contentView = glassContent
        addSubview(glassView, positioned: .above, relativeTo: focusGlassView)
        glass = glassView
      }
    } else {
      if glass != nil {
        glass?.removeFromSuperview()
        glass = nil
      }
      if fill.superview !== self { addSubview(fill) }
    }
    // Once `fill` is in its place: skip `ThemeFrameFill.apply` when neither gradient nor grain is active and none
    // was applied before (Magic/Light/Dark frame color flips).
    let wantsFill = (look.gradient?.isEmpty == false) || look.grain > 0
    if wantsFill || hasThemeFrameFill {
      ThemeFrameFill.apply(app.palette, to: fill.layer, appearance: effectiveAppearance)
      hasThemeFrameFill = wantsFill
    }
  }

  /// The size it was last laid out at (a window resized lays it out again).
  private var laidSize = CGSize.zero

  override func layout() {
    super.layout()
    laidSize = bounds.size
    let look = look
    let dark = ColorMath.isDark(effectiveAppearance)
    if let glassView = glass as? GlassView {
      glassView.frame = bounds
      glassView.cornerRadius = cornerRadius
      glassContent.frame = glassView.bounds
      fill.frame = glassContent.bounds
      // Square: the window's corner mask rounds them.
      fill.layer?.cornerRadius = 0
      fill.layer?.backgroundColor = look.background.cgColor(in: effectiveAppearance)
      accent.zPosition = 1
      accent.frame = glassContent.bounds
      accent.cornerRadius = 0
      accent.backgroundColor = look.accent.opacity(0.35).cgColor(in: effectiveAppearance)
      // The opacity on the layer, not in the color: the frame fill's opacity (`ThemeFrameFill`) is a view's, which
      // rounds the way a layer's does. The color carrying it (right for `shape.fill(color.opacity(a))`) put every
      // dark frame 1 level off (1x: sidebar-column dark 243,060 → 12,016,787 px).
      LayerMotion.set(fill.layer!, "opacity", to: focusGlass ? 0 : (dark ? look.darkFill : look.lightFill), animation: motion)
      LayerMotion.set(accent, "opacity", to: focusGlass ? 1 : 0, animation: motion)
      removeFocusGlassView()
    } else {
      fill.frame = bounds
      fill.layer?.cornerRadius = 0
      fill.layer?.backgroundColor = look.background.cgColor(in: effectiveAppearance)
      layOutSolidFocusGlass(look)
      LayerMotion.set(fill.layer!, "opacity", to: focusGlass ? 0 : 1, animation: motion)
    }
    // Once `fill` is in its frame: the theme's gradient and grain (`ThemeFrameFill`'s sublayers, made by `arrange`)
    // fill its bounds.
    if let layer = fill.layer { ThemeFrameFill.fit(layer) }
    motion = nil
    glassMotion = nil
    glassChanged = false
  }

  /// A solid frame's focus glass: the accent at 35 % in Liquid Glass behind the frame color, faded in with it, gone once
  /// faded out.
  private func layOutSolidFocusGlass(_ look: Look) {
    guard focusGlass || focusGlassView != nil else { return }
    guard !Self.bare else { return }
    let view: GlassView
    if let existing = focusGlassView as? GlassView {
      view = existing
    } else {
      view = GlassView()
      view.overDesktop = true   // the frame's focus glass: right on the desktop too
      view.wantsLayer = true  // its layer is nil until it's in a layer tree; the fade below sets that layer's opacity
      view.contentView = focusAccent
      view.alphaValue = 0
      addSubview(view, positioned: .below, relativeTo: fill)
      focusGlassView = view
    }
    view.frame = bounds
    view.cornerRadius = cornerRadius
    focusAccent.frame = view.bounds
    focusAccent.layer?.backgroundColor = look.accent.opacity(0.35).cgColor(in: effectiveAppearance)
    if let layer = view.layer { LayerMotion.set(layer, "opacity", to: focusGlass ? 1 : 0, animation: glassMotion) }
    if !focusGlass, glassChanged {
      let duration = glassMotion?.duration ?? 0
      DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
        guard let self, !self.focusGlass else { return }
        self.removeFocusGlassView()
      }
    }
  }

  private func removeFocusGlassView() {
    focusGlassView?.removeFromSuperview()
    focusGlassView = nil
  }

  /// Which way the theme fill's sublayers run depends on the layers above it: set again once it's in the window.
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { ThemeFrameFill.apply(app.palette, to: fill.layer, appearance: effectiveAppearance) }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // The gradient's colors resolve in the appearance.
    ThemeFrameFill.apply(app.palette, to: fill.layer, appearance: effectiveAppearance)
    needsLayout = true
  }
}
