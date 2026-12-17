import AppKit
import DewCore

// The app's glass seam. Every Liquid Glass view the app makes is a
// `GlassView`, and every blur material on a macOS 26+ path a `MaterialView`: our own glass in every build, never
// Apple's: `MaxGlassView` (our backdrop layer and filter chain), `MaxGlassMaterialView`
// and, under the main window, `MaxGlassWallpaperView` (RootView). Where ours can't draw (Reduce Transparency, or a
// macOS without the private classes: `MaxGlass.drawsFlat`) each draws our flat color. The lab (`make build GLASS=lab`,
// `DEW_MAX_GLASS_LAB`) also reads the glass arms (`MaxGlass`): `--dew-glass=own|system|off|offall`,
// `--dew-glass-backdrop=apple|wallpaper|live|plain` (⌃⌥⌘G cycles), `--dew-glass-strict`, `--dew-glass-proof=`,
// `--dew-glass-census=`, `--dew-glass-test=`; its Apple's glass is marked APPLE-ARM.

typealias GlassView = MaxGlassSurfaceView
typealias MaterialView = MaxMaterialView

/// Where the app's max glass reads which windows lie over the desktop picture.
@MainActor
enum MaxGlassWindows {
  /// Posted (object: the window) when a main window turns opaque over the desktop picture or see-through with live
  /// glass (`MaxGlassWallpaperView.onBacked`): its glass views arrange again.
  static let backingDidChange = MaxGlassWallpaper.backingDidChange

  /// Posted (object: the sidebar) when a sidebar is parked past the window's edge or comes back (`Sidebar.isParked`):
  /// every glass in it turns its backdrop off or on.
  static let parkingDidChange = Notification.Name("MaxGlassParkingDidChange")

  /// Glass over the desktop may be clear in `window`: it lies over the desktop picture or the plain frame, never over
  /// our flat color (`solid`: Reduce Transparency, unsupported), where each glass draws the flat color itself
  /// (`MaxGlassWallpaper.clearsOverDesktop`, the `toldClear` the wallpaper view passes on). What the window's wallpaper
  /// view last showed (`MaxGlassWallpaperView.shown`). Mini-windows and panels have none: live glass.
  static func clearsOverDesktop(_ window: NSWindow?) -> Bool {
    guard let window, let shown = MaxGlassWallpaperView.shown[window.windowNumber] else { return false }
    return shown.shows != "live" && shown.shows != "apple" && shown.shows != "solid"
  }
}

/// Dew's glass surface, with `NSGlassEffectView`'s face (`contentView`, `cornerRadius`). Which glass draws: - our glass
/// (`own`): clear when it sits right on the desktop or on the frame's glass (`overDesktop`) in a window over the
/// desktop picture or the plain frame (unless `--dew-glass-test=liveframe`), else our backdrop (`MaxGlassView`, our
/// flat color where it can't draw) under the content; - the lab only (APPLE-ARM): `--dew-glass=system`, or the `apple`
/// backdrop (⌃⌥⌘G), Apple's Liquid Glass, an `NSGlassEffectView` inside; `--dew-glass=off|offall`, no glass, the
/// content alone. It arranges again when the backdrop switches or its window's backing changes. As Apple's, the content
/// is cut to the glass's shape (`clip`: its corners, continuous); callers rely on it.
///
/// With Increase Contrast, our glass (`own`, and the `clear` one over the desktop picture; never Apple's, nor with
/// `--dew-glass=off|offall`) takes a veil and an edge (`MaxGlassContrastLook`): the veil is the clip's own
/// background, so over the backdrop and under the content (the surface's fill); the edge a 1 pt border layer over the
/// content, `edgeInset` in from the shape. Both follow `MaxGlassDisplay` live, through an observation, and the
/// appearance; the content is never made again.
@MainActor
final class MaxGlassSurfaceView: NSView {
  enum Kind: Equatable {
    case own, clear
    #if DEW_MAX_GLASS_LAB
    case apple   // APPLE-ARM
    #endif
  }

  /// The content inside the glass (`NSGlassEffectView.contentView`): sized to the glass, over it, cut to its corners.
  var contentView: NSView? {
    didSet {
      guard contentView !== oldValue else { return }
      if let apple { if #available(macOS 26, *) { (apple as? NSGlassEffectView)?.contentView = contentView } } else {
        if oldValue?.superview === clip { oldValue?.removeFromSuperview() }
        if let contentView { clip.addSubview(contentView) }
      }
      needsLayout = true
    }
  }

  var cornerRadius: CGFloat = 0 { didSet { if cornerRadius != oldValue { needsLayout = true } } }

  /// The opaque page above the glass, in this view's flipped coordinates.
  var opaqueCutout: MaxGlassCutout? {
    didSet {
      if opaqueCutout != oldValue {
        own?.opaqueCutout = opaqueCutout
        needsLayout = true
      }
    }
  }

  /// Whether our glass cuts its content to its corners (Apple's always does). Off, the glass and the veil are in the
  /// shape behind the content, the content as it is. The window's frame (`FrameBackground`) relies on that: its fill
  /// reaches the window's own corner mask, where a fill cut to the same radius left the anti-aliased corner pixels to
  /// what lies under it (a darker rim in light, a lighter one in dark, every window capture). Off for the frame
  /// only. Off, the clip has no corner radius at all and the veil is a rounded layer of its own (`veil`): with the
  /// radius on the clip, the clip view went on cutting its content at the window's corners however its `masksToBounds`
  /// and `clipsToBounds` were set (a corner probe: the clip view, radius 16, masking; with the cut off,
  /// the corner pixels match the reference capture value for value).
  var clipsContent = true {
    didSet {
      clip.clipsToBounds = clipsContent
      clip.layer?.masksToBounds = clipsContent
      applyContrast()
      needsLayout = true
    }
  }

  /// The corners as circular arcs, not continuous: a 30 pt glass with radius 15 is then a circle, where continuous
  /// corners made a rounded square (the workspace title's bubble; measured 20 Nov). Off by default.
  var circularCorners = false {
    didSet {
      guard circularCorners != oldValue else { return }
      clip.layer?.cornerCurve = circularCorners ? .circular : .continuous
      edge?.cornerCurve = circularCorners ? .circular : .continuous
      needsLayout = true
    }
  }

  /// The glass sits right on the desktop (the frame, the sign-in and setup cards, the incognito new page) or on the
  /// frame's glass (the sidebar's cards, workspace row, update card).
  var overDesktop = false { didSet { if overDesktop != oldValue { arrange() } } }

  /// The glass lies on a picture the page has already frosted (the hub's cards on `NewPage`'s frost). Our glass draws
  /// only its fill there, keeping Increase Contrast's veil and edge; with Reduce Transparency it keeps its backdrop,
  /// which draws the flat color.
  var overFrostedUnderlay = false { didSet { if overFrostedUnderlay != oldValue { arrange() } } }

  /// How far in from the glass's shape its Increase Contrast edge is drawn: 1 under a clip that cuts the panel 1 pt in
  /// (`PanelGlass.rimInset`), where an edge on the shape itself would be cut away.
  var edgeInset: CGFloat = 0 { didSet { if edgeInset != oldValue { needsLayout = true } } }

  private(set) var kind: Kind?
  /// The lab's Apple glass (an `NSGlassEffectView`, macOS 26 only).
  private var apple: NSView?
  private var own: MaxGlassView?
  /// Our glass's content holder: the content cut to the glass's corners, as `NSGlassEffectView` cuts it.
  private let clip = NSView()
  /// Increase Contrast's edge (`MaxGlassContrastLook.edge`): made the first time it's wanted, hidden when not.
  private var edge: CALayer?
  /// Increase Contrast's veil when the content isn't cut (`clipsContent` off): a layer of its own in the glass's shape, at
  /// the bottom of the clip (under the content), so the clip itself carries no corner radius.
  private var veil: CALayer?
  /// `MaxGlassDisplay`'s two flags, read in `displayFlags`; `applyContrast` reads only these.
  private var increaseContrast = false
  private var reduceTransparency = false
  private var displayFlags: StateObservation?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    clip.wantsLayer = true
    clip.clipsToBounds = true
    clip.layer?.masksToBounds = true
    clip.layer?.cornerCurve = .continuous
    // Follows the glass's size at once too (layout sets it again): a caller that sizes the glass, then its content, in
    // its own layout never sees the content cut to an old size for a frame.
    clip.autoresizingMask = [.width, .height]
    // Selector observers: the notification center drops them when the view goes.
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(backdropChanged), name: MaxGlassBackdrop.didChange, object: nil)
    center.addObserver(self, selector: #selector(backingChanged(_:)), name: MaxGlassWindows.backingDidChange, object: nil)
    center.addObserver(self, selector: #selector(parkingChanged), name: MaxGlassWindows.parkingDidChange, object: nil)
    let flags = MaxGlassDisplay.shared
    increaseContrast = flags.increaseContrast
    reduceTransparency = flags.reduceTransparency
    displayFlags = StateObservation(value: { [flags.increaseContrast, flags.reduceTransparency] }, changed: { [weak self] _ in
      guard let self else { return }
      self.increaseContrast = flags.increaseContrast
      self.reduceTransparency = flags.reduceTransparency
      self.applyContrast()
      // Over a frosted picture, Reduce Transparency picks the glass (`overFrostedUnderlay`).
      if self.overFrostedUnderlay { self.arrange() }
    })
    // No glass until it's in a window (`arrange`): the callers set `overDesktop` after init, and which glass it is
    // depends on the window.
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  @objc private func backdropChanged() { arrange() }

  @objc private func backingChanged(_ note: Notification) {
    guard let window, (note.object as? NSWindow) === window else { return }
    arrange()
    own?.matchWindowOpacity()
  }

  /// A sidebar parked or unparked (`Sidebar.setParked`): it reaches every glass in the sidebar's subtree (the panel,
  /// the now-playing and update cards, the workspace row). Unparked in the same turn the sidebar starts to come back,
  /// so its backdrop is on for the slide in (`MaxGlassView.parked`).
  @objc private func parkingChanged() { own?.setParked(Sidebar.isParked(self), immediately: true) }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    arrange()
    own?.setParked(Sidebar.isParked(self), immediately: true)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    own?.dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    applyContrast()
  }

  /// `MaxGlassModifier`'s Increase Contrast look for the glass that draws now: on our glass only (in the lab, the
  /// modifier is only `liquidGlass(in:)`'s `own` arm, and Apple's backdrop takes the setting by itself).
  private var contrast: MaxGlassContrastLook? {
    guard kind != nil else { return nil }
    #if DEW_MAX_GLASS_LAB   // APPLE-ARM
    guard MaxGlass.mode == .own, kind != .apple else { return nil }
    #endif
    return MaxGlassContrastLook.make(increase: increaseContrast,
                                     dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
                                     reduceTransparency: reduceTransparency)
  }

  /// Puts the veil and edge on or off, or in the appearance's colors: at once.
  private func applyContrast() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let look = contrast
    // Over the backdrop, under the content: the clip is above `own` and holds the content (`MaxGlassModifier`'s
    // `content.background`, inside `MaxGlassBackground`).
    if clipsContent {
      clip.layer?.backgroundColor = look?.veil
      veil?.isHidden = true
    } else {
      clip.layer?.backgroundColor = nil
      if let color = look?.veil {
        let layer = veil ?? {
          let layer = CALayer()
          layer.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(),
                           "hidden": NSNull()]
          layer.zPosition = -1
          clip.layer?.insertSublayer(layer, at: 0)
          veil = layer
          needsLayout = true
          return layer
        }()
        layer.cornerCurve = circularCorners ? .circular : .continuous
        layer.backgroundColor = color
        layer.isHidden = false
      } else {
        veil?.isHidden = true
      }
    }
    guard let look else {
      edge?.isHidden = true
      return
    }
    let line = edge ?? {
      let line = CALayer()
      line.actions = ["bounds": NSNull(), "position": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull(),
                      "cornerRadius": NSNull(), "hidden": NSNull()]
      line.cornerCurve = circularCorners ? .circular : .continuous
      // Over the content: a layer added by hand sits under the subviews' layers otherwise (as `PanelGlass`'s rim).
      line.zPosition = 1
      layer?.addSublayer(line)
      edge = line
      needsLayout = true
      return line
    }()
    if line.isHidden { line.isHidden = false; needsLayout = true }
    line.borderColor = look.edge
    line.borderWidth = look.edgeWidth
  }

  /// Which glass draws now (`MaxGlassModifier`'s choice), read once the view is in a window (`arrange`).
  private var wanted: Kind {
    #if DEW_MAX_GLASS_LAB   // APPLE-ARM
    switch MaxGlass.mode {
    case .system: return .apple
    case .off, .offAll: return .clear
    case .own: if MaxGlassBackdrop.shared.backdrop == .apple { return .apple }
    }
    #endif
    if overDesktop, MaxGlassWindows.clearsOverDesktop(window), !MaxGlass.tests.contains("liveframe") { return .clear }
    // On a picture already frosted: its fill alone (Reduce Transparency keeps our backdrop's flat color).
    if overFrostedUnderlay, !reduceTransparency { return .clear }
    return .own
  }

  /// Puts the glass `wanted` names under the content, if it changed (a view's glass changes only on a switch or a
  /// change of where it sits, never per frame). Only in a window: the first glass is made when it first gets one, and a
  /// view taken out of its window keeps the glass it has (a window round trip rebuilds nothing).
  private func arrange() {
    guard window != nil else { return }
    let next = wanted
    guard next != kind else { return }
    kind = next
    let content = contentView
    if let apple {
      if #available(macOS 26, *) { (apple as? NSGlassEffectView)?.contentView = nil }
      apple.removeFromSuperview()
      self.apple = nil
    }
    own?.removeFromSuperview()
    own = nil
    if content?.superview === clip { content?.removeFromSuperview() }
    clip.removeFromSuperview()
    switch next {
    #if DEW_MAX_GLASS_LAB
    case .apple:   // APPLE-ARM
      if #available(macOS 26, *) {
        let glass = NSGlassEffectView(frame: bounds)
        glass.cornerRadius = cornerRadius
        glass.contentView = content
        addSubview(glass)
        apple = glass
      }
    #endif
    case .own:
      let glass = MaxGlassView(frame: bounds)
      glass.outline = .rect(radius: cornerRadius, continuous: !circularCorners)
      glass.opaqueCutout = opaqueCutout
      glass.dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      glass.setParked(Sidebar.isParked(self), immediately: true)
      addSubview(glass)
      own = glass
      addSubview(clip)
      if let content { clip.addSubview(content) }
    case .clear:
      addSubview(clip)
      if let content { clip.addSubview(content) }
    }
    applyContrast()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    if let apple {
      apple.frame = bounds
      if #available(macOS 26, *) { (apple as? NSGlassEffectView)?.cornerRadius = cornerRadius }
    } else {
      if let own {
        own.frame = bounds
        own.outline = .rect(radius: cornerRadius, continuous: !circularCorners)
      }
      clip.frame = bounds
      let clipRadius = clipsContent ? cornerRadius : 0
      if clip.layer?.cornerRadius != clipRadius { clip.layer?.cornerRadius = clipRadius }
      if let veil, !veil.isHidden {
        veil.frame = clip.bounds
        veil.cornerRadius = cornerRadius
      }
      contentView?.frame = clip.bounds
    }
    if let edge, !edge.isHidden {
      // A border is drawn inside its layer's bounds: the edge's whole width inside the shape, `edgeInset` in, in the
      // shape's own corner radius (a stroke of the same shape, padded).
      edge.frame = bounds.insetBy(dx: edgeInset, dy: edgeInset)
      edge.cornerRadius = cornerRadius
    }
  }
}

/// The app's blur material, with `NSVisualEffectView`'s face (`material`, `blendingMode`, `state`, `maskImage`): our
/// `MaxGlassMaterialView`, `ownMaterial` or the material for the two Dew uses (`.popover`; any other `.fullScreenUI`),
/// opaque in our flat color where it can't draw. The lab's Apple's arm (APPLE-ARM: not `MaxGlass.drawsOwnMaterials`)
/// keeps the system's. Which one is fixed when it's set up (a material made after a switch to Apple's glass is
/// Apple's). A mask image's cap insets give the corner radius (`PeekBlur.roundedMask`: a rounded rect, circular).
@MainActor
final class MaxMaterialView: NSView {
  var material: NSVisualEffectView.Material = .fullScreenUI { didSet { if material != oldValue { arrange() } } }
  var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow { didSet { if blendingMode != oldValue { arrange() } } }
  var state: NSVisualEffectView.State = .followsWindowActiveState { didSet { system?.state = state } }
  var maskImage: NSImage? {
    didSet {
      system?.maskImage = maskImage
      own?.outline = Self.outline(maskImage)
    }
  }
  /// Ours in place of `material` (the agent pick bar and composer: `.regular`).
  var ownMaterial: MaxGlassMaterial? { didSet { if ownMaterial != oldValue { arrange() } } }

  private var system: NSVisualEffectView?
  private var own: MaxGlassMaterialView?

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    arrange()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var wanted: MaxGlassMaterial? {
    #if DEW_MAX_GLASS_LAB   // APPLE-ARM
    guard MaxGlass.drawsOwnMaterials else { return nil }
    #endif
    if let ownMaterial { return ownMaterial }
    return material == .popover ? .popover : .fullScreenUI
  }

  private func arrange() {
    system?.removeFromSuperview()
    system = nil
    own?.removeFromSuperview()
    own = nil
    if let wanted {
      let view = MaxGlassMaterialView(material: wanted, behindWindow: blendingMode == .behindWindow)
      view.outline = Self.outline(maskImage)
      view.frame = bounds
      view.autoresizingMask = [.width, .height]
      addSubview(view)
      own = view
    } else {
      // APPLE-ARM: the lab's system material (`wanted` is never nil in the product).
      let view = NSVisualEffectView(frame: bounds)
      view.material = material
      view.blendingMode = blendingMode
      view.state = state
      view.maskImage = maskImage
      view.autoresizingMask = [.width, .height]
      addSubview(view)
      system = view
    }
  }

  private static func outline(_ mask: NSImage?) -> MaxGlassOutline {
    .rect(radius: mask?.capInsets.top ?? 0, continuous: false)
  }

  override func layout() {
    super.layout()
    system?.frame = bounds
    own?.frame = bounds
  }
}
