import AppKit
import DewCore
import QuartzCore

// The toolbar band's Core Animation fill (moved out of PaneCardViews.swift): it draws a `PaneToolbarTint`
// (docs/app-ui.md).

final class ToolbarBandFillView: NSView {
  struct Look: Equatable {
    var tint: PaneToolbarTint
    var start: CGFloat
    var end: CGFloat
  }

  static let fadeDuration: CFTimeInterval = 0.2
  /// `DEW_BAND_FADE_EVERY_SAMPLE=1` (read once at launch): every new color fades, however small (the old way). Kill
  /// switch for `ToolbarBandFade`'s small-change step. Also on with `DEW_PANE_TOP_SEED_ALWAYS=1` (and so with
  /// `DEW_PANE_ATTACH_OLD=1`): the page-host lane's ladder, this change is only run on top of those.
  static let fadesEverySample = ProcessInfo.processInfo.environment["DEW_BAND_FADE_EVERY_SAMPLE"] == "1"
    || BrowserContainerView.seedsTopAlways
  private var look: Look?
  /// `ToolbarBandFill.pageID` as of the last update.
  var pageID: UUID?
  /// The visible look's layer (on top of the fills); layers under it are earlier looks still fading out from under it.
  private var top: CAGradientLayer?
  /// Over the fills, along the bottom: never stretched to the band or removed with an old look.
  private let divider = CALayer()
  private var dividerHeight: CGFloat = 1
  private var dividerColor: CGColor?
  private var dividerScale: CGFloat = 0
  private var cornerRadius: CGFloat = 0
  private let cutBackMask = PeekCutBackMask()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    divider.isHidden = true
    layer?.addSublayer(divider)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    applyTopCorners()
  }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for sublayer in layer?.sublayers ?? [] where sublayer !== divider { sublayer.frame = bounds }
    placeDivider()
    CATransaction.commit()
    applyTopCorners()
    if let layer { cutBackMask.place(on: layer) }
  }

  private func applyTopCorners() {
    guard let layer else { return }
    let flipped = layer.contentsAreFlipped()
    let top: CACornerMask = flipped ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if layer.cornerRadius != cornerRadius { layer.cornerRadius = cornerRadius }
    if layer.cornerCurve != WindowCorners.layerCurve { layer.cornerCurve = WindowCorners.layerCurve }
    if layer.maskedCorners != top { layer.maskedCorners = top }
    CATransaction.commit()
  }

  /// The frames the fills and the divider take at `size`, for a caller that moves them on its own curve while the band
  /// slides (the slides run on the render server: `layout()` runs once, at the end size).
  func insideFrames(at size: CGSize) -> [(layer: CALayer, frame: CGRect)] {
    (layer?.sublayers ?? []).map { sublayer in
      sublayer === divider
        ? (sublayer, CGRect(x: 0, y: size.height - dividerHeight, width: size.width, height: dividerHeight))
        : (sublayer, CGRect(origin: .zero, size: size))
    }
  }

  /// The divider in `color` (nil: none), one pixel at `scale`.
  func showDivider(_ color: CGColor?, scale: CGFloat) {
    guard dividerColor != color || dividerScale != scale else { return }
    dividerColor = color
    dividerScale = scale
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    divider.isHidden = color == nil
    divider.backgroundColor = color
    dividerHeight = 1 / max(1, scale)
    placeDivider()
    CATransaction.commit()
  }

  private func placeDivider() {
    divider.frame = CGRect(x: 0, y: bounds.height - dividerHeight, width: bounds.width, height: dividerHeight)
  }

  /// Cuts the band back with its card behind a Peek, on the Peek's spring: a mask the pane's size, `inset` in on every
  /// side, so its top corners and sides are the card's (`PeekCutBack`) and its bottom is past the band's. At rest
  /// (`inset == 0`), the mask is removed and the layer's own top-two `maskedCorners` clip the top corners so no full-pane
  /// mask extends over the page below.
  func cutBack(by inset: CGFloat, cornerRadius: CGFloat, pane: CGSize) {
    self.cornerRadius = cornerRadius
    applyTopCorners()
    guard let layer else { return }
    // As wide as the band is now (it follows its card on every frame), as tall as the pane: the corners are the card's.
    cutBackMask.set(inset, cornerRadius: cornerRadius, on: layer,
                    area: { bounds in CGRect(x: 0, y: 0, width: bounds.width, height: pane.height) })
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    // Frame and title-bar colors resolve per appearance.
    if let look, let top { configure(top, look) }
  }

  func show(_ new: Look, fade: Bool) {
    if new == look, !fade, let top {
      // Another page with the same look as a fade still running: its look at once, not the last page's fade.
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      top.removeAnimation(forKey: "fadeIn")
      CATransaction.commit()
      removeLayers(under: top)
      return
    }
    guard new != look, let host = layer else { return }
    if let previous = look, let top, previous.tint == new.tint {
      // Only the gradient span shifted (e.g. during live window resize): update in place without allocating or tearing
      // down a CAGradientLayer on every resize pixel.
      look = new
      if !fade {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        top.removeAnimation(forKey: "fadeIn")
        CATransaction.commit()
        removeLayers(under: top)
      }
      if let appearance = new.tint.appearance, case .gradient = appearance {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        top.startPoint = CGPoint(x: new.start, y: 0.5)
        top.endPoint = CGPoint(x: new.end, y: 0.5)
        CATransaction.commit()
      }
      return
    }
    let previous = look
    // A color change on the same page that no one can see, its controls unchanged: no crossfade (`ToolbarBandFade`).
    // Measured against the color shown, so small changes in a row still fade once they add up to a visible one.
    if fade, let previous, let top, previous.tint != new.tint, keepsControls(previous.tint, new.tint) {
      let distance = bandLook(previous.tint).flatMap { a in bandLook(new.tint).map { ToolbarBandFade.distance(a, $0) } }
        ?? .infinity
      let step = ToolbarBandFade.step(distance: distance, everySample: Self.fadesEverySample)
      if step != .fade {
        ShellPerfCounters.band(step, page: pageID)
        // Left as drawn only while the band's span is the same (else the span moves at once, as before), and only between a
        // page's own colors: a palette color (the title-bar cover, the frame) is redrawn per appearance, so a change to or
        // from one is taken.
        if step == .snap || previous.start != new.start || previous.end != new.end || previous.tint.appearance == nil
            || new.tint.appearance == nil {
          look = new
          configure(top, new)
        }
        return
      }
    }
    look = new
    let fill = CAGradientLayer()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.frame = bounds
    configure(fill, new)
    host.insertSublayer(fill, below: divider)
    CATransaction.commit()
    top = fill
    // A new page in the pane, or only the gradient's span moved (a resize): at once. Also when the band turns from light to
    // dark or back, or its ink changes (`ToolbarInk.strong`): the controls on it change at once, and over the old fill
    // they'd be light on light (or dark on dark, or faint) for the whole fade.
    guard fade, let previous, previous.tint != new.tint, keepsControls(previous.tint, new.tint) else {
      removeLayers(under: fill)
      return
    }
    ShellPerfCounters.band(.fade, page: pageID)
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self, weak fill] in
      guard let self, let fill, fill.superlayer != nil else { return }
      self.removeLayers(under: fill)
    }
    let animation = CABasicAnimation(keyPath: "opacity")
    animation.fromValue = 0
    animation.toValue = 1
    animation.duration = Motion.duration(Self.fadeDuration)
    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    fill.add(animation, forKey: "fadeIn")
    CATransaction.commit()
  }

  /// The controls on the band look the same on both: the same appearance and ink (a fade keeps them over both fills).
  private func keepsControls(_ a: PaneToolbarTint, _ b: PaneToolbarTint) -> Bool {
    resolvedDark(a) == resolvedDark(b) && a.ink?.strong == b.ink?.strong
  }

  /// The band's colors as `configure` draws them: the page's look, or the one color of a palette band (resolved in
  /// this view's appearance, as `configure` does); none when it's clear (New Page): such a change is never a small one.
  private func bandLook(_ tint: PaneToolbarTint) -> ToolbarAppearance? {
    if tint.overBackdrop { return nil }
    if let appearance = tint.appearance { return appearance }
    return .solid(tint.color.srgbRGBA(for: effectiveAppearance))
  }

  /// The band's controls are on a dark appearance (the tint's, else the window's).
  private func resolvedDark(_ tint: PaneToolbarTint) -> Bool {
    tint.colorScheme.map { $0 == .dark } ?? ColorMath.isDark(effectiveAppearance)
  }

  private func removeLayers(under fill: CALayer) {
    guard let sublayers = layer?.sublayers, let index = sublayers.firstIndex(of: fill) else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for below in sublayers[..<index] where below !== divider { below.removeFromSuperlayer() }
    CATransaction.commit()
  }

  private func configure(_ fill: CAGradientLayer, _ look: Look) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fill.startPoint = CGPoint(x: look.start, y: 0.5)
    fill.endPoint = CGPoint(x: look.end, y: 0.5)
    if let appearance = look.tint.appearance, case .gradient = appearance {
      // Sampled densely from the encoded-sRGB interpolation (the page's CSS one), whatever space Core Animation mixes in.
      // The points `ToolbarBandFade` compares two looks at.
      let count = ToolbarBandFade.samplePoints
      fill.colors = ToolbarBandFade.samples(appearance).map(\.cgColor)
      fill.locations = (0..<count).map { NSNumber(value: Double($0) / Double(count - 1)) }
    } else {
      var cg = CGColor(gray: 1, alpha: 1)
      effectiveAppearance.performAsCurrentDrawingAppearance {
        cg = (look.tint.nsColor.usingColorSpace(.sRGB) ?? look.tint.nsColor).cgColor
      }
      fill.colors = [cg, cg]
      fill.locations = nil
    }
    CATransaction.commit()
  }
}

extension RGBA {
  var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}
