// Max glass's materials, with a denser fill under Increase Contrast.
import AppKit
import QuartzCore

/// The app's stand-ins for the AppKit blur materials Dew uses (`NSVisualEffectView` and SwiftUI's `.regularMaterial`),
/// rebuilt layer for layer on our own backdrop layer from what macOS 27 builds for them (probe on a
/// development Mac): a backdrop with `sdrNormalize`, a gaussian blur and a saturation boost, a fill, and a
/// tone layer blended darken (light) or lighten (dark). Within the window they sample only Dew's own layers, in Dew's
/// process, as the system's do; behind the window, WindowServer samples what's behind.
public enum MaxGlassMaterial: Sendable, Equatable {
  /// `NSVisualEffectView.Material.fullScreenUI`.
  case fullScreenUI
  /// `NSVisualEffectView.Material.popover`.
  case popover
  /// SwiftUI's `.regularMaterial`.
  case regular
  /// Dew's `GlassEffect` (CommandSurfaces.swift): the material's backdrop blur alone at `radius`, with or without its
  /// gray 50 % at 30 % lighten tone.
  case blurOnly(radius: Double, toned: Bool)

  struct Recipe {
    var scale: Double
    var saturation: Double?
    var blurRadius: Double
    /// Saturation before the blur (SwiftUI's material) or after it (AppKit's).
    var saturateFirst = false
    var normalize = true
    var fill: CGColor?
    var tone: CGColor?
    var toneBlend: String?
  }

  func recipe(dark: Bool) -> Recipe {
    func gray(_ v: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: v, green: v, blue: v, alpha: a) }
    let lightFill = CGColor(srgbRed: 0.9646, green: 0.9648, blue: 0.9646, alpha: 1)
    switch self {
    case .fullScreenUI:
      return Recipe(scale: 0.125, saturation: dark ? 1.8 : 1.9, blurRadius: 30,
                    fill: dark ? gray(0.1569, 0.5) : lightFill.copy(alpha: 0.48), tone: dark ? gray(0.095) : gray(0.96),
                    toneBlend: dark ? "lightenBlendMode" : "darkenBlendMode")
    case .popover:
      return Recipe(scale: 0.125, saturation: 2, blurRadius: 30,
                    fill: dark ? gray(0.1569, 0.6) : lightFill.copy(alpha: 0.6), tone: dark ? gray(0.11) : gray(0.945),
                    toneBlend: dark ? "lightenBlendMode" : "darkenBlendMode")
    case .regular:
      return Recipe(scale: 0.25, saturation: 2, blurRadius: 60, saturateFirst: true, normalize: false,
                    fill: dark ? gray(0.1569, 0.6) : lightFill.copy(alpha: 0.6), tone: dark ? gray(0.11) : gray(0.945),
                    toneBlend: dark ? "lightenBlendMode" : "darkenBlendMode")
    case let .blurOnly(radius, toned):
      return Recipe(scale: 0.125, saturation: nil, blurRadius: radius, normalize: false, fill: nil,
                    tone: toned ? gray(0.5, 0.3) : nil, toneBlend: toned ? "lightenBlendMode" : nil)
    }
  }
}

/// An AppKit view drawing a `MaxGlassMaterial`. `behindWindow` samples what's behind the window (WindowServer), else
/// only Dew's own layers under it; fixed when it's made. With Reduce Transparency or on a macOS without the private
/// classes (`MaxGlassRecipe.drawsFlat`) it draws its fill opaque, no backdrop; in the lab's `--dew-glass=offall`, the
/// fill and tone without a backdrop. With Increase Contrast its fill is denser (`MaxGlassRecipe.contrastFill`), as the
/// system's materials go; `blurOnly` has no fill and stays as it is (Dew's blur covers behind a modal, with no text on them).
///
/// Unlike `MaxGlassView`, a `behindWindow` material doesn't follow its window turning opaque over the desktop picture
/// (`MaxGlassView.matchWindowOpacity`): it keeps sampling behind the window. Dormant: the ones made
/// `behindWindow` (`ShellChrome`'s and `GlassEffect`'s, by blending mode) sit in see-through windows today; one put in a
/// main window with wallpaper glass would need it.
public final class MaxGlassMaterialView: NSView {
  public var material: MaxGlassMaterial { didSet { if material != oldValue { apply() } } }
  public let behindWindow: Bool
  /// Its shape (the system views took a mask image for rounded corners; the app has no free-path cut, `MaxGlassOutline`).
  public var outline: MaxGlassOutline = .rect(radius: 0, continuous: true) {
    didSet { if !outline.sameCut(as: oldValue) { cutChanged = true; needsLayout = true } }
  }
  private var cutChanged = true
  private var laidOutBounds: CGRect?
  /// Takes no clicks (the Dew Agent report's glass).
  public var passesClicks = false

  private let root = CALayer()
  private let backdrop: CALayer
  private let fill = CALayer()
  private let tone = CALayer()

  public init(material: MaxGlassMaterial, behindWindow: Bool = false) {
    self.material = material
    self.behindWindow = behindWindow
    backdrop = MaxGlassRecipe.makeBackdrop(windowServerAware: behindWindow && !MaxGlass.tests.contains("noaware"))
    super.init(frame: .zero)
    layer = root
    wantsLayer = true
    root.addSublayer(backdrop)
    root.addSublayer(fill)
    root.addSublayer(tone)
    apply()
    // A selector observer: the notification center drops it when the view goes.
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  @objc private func displayOptionsChanged() { apply() }

  @available(*, unavailable) public required init?(coder: NSCoder) { fatalError() }

  // In or out of a window, hidden or shown: what a mini-window counts of the glass in it (`MaxGlassPresence`).
  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    MaxGlassPresence.note(self, window: window)
  }

  public override func viewDidHide() {
    super.viewDidHide()
    MaxGlassPresence.note(self, window: window)
  }

  public override func viewDidUnhide() {
    super.viewDidUnhide()
    MaxGlassPresence.note(self, window: window)
  }

  public override var isFlipped: Bool { true }
  public override func hitTest(_ point: NSPoint) -> NSView? { passesClicks ? nil : super.hitTest(point) }

  public override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    apply()
  }

  public override func layout() {
    super.layout()
    guard cutChanged || laidOutBounds != bounds else { return }
    cutChanged = false
    laidOutBounds = bounds
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    backdrop.frame = bounds
    fill.frame = bounds
    tone.frame = bounds
    let (radius, curve) = outline.corner(in: bounds.size)
    root.cornerRadius = radius
    root.cornerCurve = curve
    root.masksToBounds = radius > 0
    CATransaction.commit()
  }

  private func apply() {
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let recipe = material.recipe(dark: dark)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    fill.backgroundColor = MaxGlass.increasesContrast
      ? MaxGlassRecipe.contrastFill(recipe.fill) : recipe.fill
    tone.backgroundColor = recipe.tone
    tone.compositingFilter = recipe.toneBlend
    // Our flat color (Reduce Transparency, or a macOS without the private classes): the fill, opaque, no backdrop.
    let flat = MaxGlassRecipe.drawsFlat
    #if DEW_MAX_GLASS_LAB
    let floor = MaxGlass.mode == .offAll   // the lab's all-backdrop floor: the fill and tone, no backdrop
    #else
    let floor = false
    #endif
    guard !flat, !floor else {
      backdrop.filters = nil
      MaxGlassRecipe.setEnabled(backdrop, false)
      // Opaque, so nothing under it reads through; a material without a fill of its own (`blurOnly`) takes the gray.
      if flat { fill.backgroundColor = recipe.fill?.copy(alpha: 1) ?? MaxGlassRecipe.reducedFill(dark: dark) }
      return
    }
    MaxGlassRecipe.setEnabled(backdrop, true)
    backdrop.setValue(recipe.scale, forKey: "scale")
    var filters: [NSObject] = []
    if recipe.normalize, let f = MaxGlassRecipe.filter("sdrNormalize") { filters.append(f) }
    let saturate = recipe.saturation.flatMap { amount in
      MaxGlassRecipe.filter("colorSaturate").map { $0.setValue(amount, forKey: "inputAmount"); return $0 }
    }
    if recipe.saturateFirst, let saturate { filters.append(saturate) }
    if let blur = MaxGlassRecipe.filter("gaussianBlur") {
      blur.setValue(recipe.blurRadius, forKey: "inputRadius")
      blur.setValue(true, forKey: "inputNormalizeEdges")
      filters.append(blur)
    }
    if !recipe.saturateFirst, let saturate { filters.append(saturate) }
    backdrop.filters = filters
  }
}
