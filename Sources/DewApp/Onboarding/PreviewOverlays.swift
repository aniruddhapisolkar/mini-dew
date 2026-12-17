import AppKit
import DewCore
import QuartzCore

// What a setup step puts over the app preview's page or window (Onboarding/SetupPreviewOverlays.swift, in AppKit):
// macOS's default-browser prompt (Default browser) and, while the real one is up, the note to answer it
// (`MacOSAskingOverlay`). Each is a view in the preview
// window's stack (`PreviewWindow`), at its scaled place, its glass a view of its own (`PreviewGlassPane`) with what
// it shows drawn over the glass's fill in the window's points. The look tiles and the member card are the setup's
// (`SetupLookThumbnail`, `MemberCardView`).

/// macOS's own default-browser prompt over the app (SetupPreviewOverlays.swift's `DefaultBrowserAlert`, in AppKit): what
/// the system shows, so the step says it's coming, and the pointer rests on the button to click. The window dimmed
/// (black 18 % dark / 8 % light, in its 16 pt corners); the prompt (330 pt wide, 24 pt in, r26, white 16 % dark / 97 %
/// light at 92 % on glass, a shadow of black 35 %, r40, 16 down) centered over the page rather than the window (152 pt
/// right of the middle), so the sidebar still reads as the app behind it: Dew's icon (64 pt), the question (15 pt bold,
/// centered), "Use “Dew”" (blue, the pointer on it) and "Keep “<current>”" (primary at 8 %), capsules 34 high, 8 apart.
/// Its frame is the preview window's.
@MainActor
final class DefaultBrowserAlert: NSView {
  private let app: AppState
  /// The browser macOS will offer to keep.
  private(set) var current: String
  private let dim = PreviewFlipped()
  private let panel = PreviewGlassPane()
  private static let width: CGFloat = 330
  private static let blue = NSColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1)

  init(app: AppState, current: String) {
    self.app = app
    self.current = current
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    dim.wantsLayer = true
    addSubview(dim)
    addSubview(panel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Drawn naming `current`, the window drawn at `scale` (`ink` pixels per window point).
  func update(current: String, scale: CGFloat, ink: CGFloat, animation: Animation?) {
    self.current = current
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.cornerRadius = 16 * scale
    dim.frame = bounds
    dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.18 : 0.08).cgColor
    CATransaction.commit()

    let width = Self.width, inset: CGFloat = 24, column = width - 2 * inset
    let question = PreviewInk.text("Do you want to change your default web browser to “Dew” or keep using “\(current)”?",
                                       // text-size: intro
                                       font: .systemFont(ofSize: 15, weight: .bold), color: .labelColor, maxWidth: column, multiline: true,
                                       alignment: .center, appearance: appearance, scale: ink)
    let questionHeight = question?.size.height ?? 0
    let height = inset + 64 + 14 + questionHeight + 14 + 34 + 8 + 34 + inset
    let window = SetupPreviewSpec.windowSize
    panel.style(cornerRadius: 26, fill: (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.97, alpha: 1)).withAlphaComponent(0.92),
                shadow: PreviewGlassPane.Shadow(opacity: 0.35, radius: 40, y: 16))
    panel.place(CGRect(x: (window.width - width) / 2 + 152, y: (window.height - height) / 2, width: width, height: height), scale: scale,
                animation: animation)
    panel.draw(ink: ink, appearance: appearance) { content, ink in
      // Dew's icon on its plate (`SetupAppIcon(image: SetupAppIcon.dew, size: 64)`).
      content.addSublayer(Self.appIcon(NSApp.applicationIconImage, size: 64, origin: CGPoint(x: (width - 64) / 2, y: inset), dark: dark,
                                       appearance: appearance, scale: ink))
      var y = inset + 64 + 14
      if let question {
        content.addSublayer(question.layer(origin: CGPoint(x: inset + (column - question.size.width) / 2, y: y)))
      }
      y += questionHeight + 14
      // "Use “Dew”", with the pointer resting on it: what to click when the real one shows.
      let use = CGRect(x: inset, y: y, width: column, height: 34)
      content.addSublayer(Self.capsule(use, fill: Self.blue.cgColor))
      // text-size: intro
      if let label = PreviewInk.text("Use “Dew”", font: .systemFont(ofSize: 14, weight: .medium), color: .white, maxWidth: column,
                                         appearance: appearance, scale: ink) {
        content.addSublayer(label.layer(origin: CGPoint(x: use.midX - label.size.width / 2, y: use.midY - label.size.height / 2)))
      }
      content.addSublayer(Self.pointer(at: CGPoint(x: use.midX + 62, y: use.midY + 22), appearance: appearance, scale: ink))
      let keep = CGRect(x: inset, y: use.maxY + 8, width: column, height: 34)
      content.addSublayer(Self.capsule(keep, fill: NSColor.labelColor.opacity(0.08).cgColor(in: appearance)))
      // text-size: intro
      if let label = PreviewInk.text("Keep “\(current)”", font: .systemFont(ofSize: 14, weight: .medium), color: .labelColor, maxWidth: column,
                                         appearance: appearance, scale: ink) {
        content.addSublayer(label.layer(origin: CGPoint(x: keep.midX - label.size.width / 2, y: keep.midY - label.size.height / 2)))
      }
    }
  }

  private static func capsule(_ rect: CGRect, fill: CGColor) -> CALayer {
    // A capsule: the layer's own background in Core Animation's continuous corner (Shapes.fill).
    let shape = StillLayer()
    Shapes.fill(shape, rect, radius: rect.height / 2)
    shape.backgroundColor = fill
    return shape
  }

  /// The pointer: `cursorarrow` black-weight white (26 pt) under regular black (22 pt), a soft shadow (black 30 %, r2,
  /// 1 down).
  private static func pointer(at center: CGPoint, appearance: NSAppearance, scale: CGFloat) -> CALayer {
    let group = StillLayer()
    let room: CGFloat = 20
    group.frame = CGRect(x: center.x - room, y: center.y - room, width: 2 * room, height: 2 * room)
    group.shadowColor = NSColor.black.cgColor
    group.shadowOpacity = 0.3
    group.shadowRadius = 2
    group.shadowOffset = CGSize(width: 0, height: PreviewShadow.down)
    for (size, weight, color) in [(CGFloat(26), NSFont.Weight.black, NSColor.white), (CGFloat(22), NSFont.Weight.regular, NSColor.black)] {
      guard let glyph = PreviewInk.symbol("cursorarrow", pointSize: size, weight: weight, color: color, appearance: appearance, scale: scale) else {
        continue
      }
      group.addSublayer(glyph.layer(origin: CGPoint(x: room - glyph.size.width / 2, y: room - glyph.size.height / 2)))
    }
    return group
  }

  /// An app's icon (SetupPieces.swift's `SetupAppIcon` with an image): the icon at `size` on a white plate 80 % its size
  /// (r22.5 % of that; 92 % in dark), so a white plate still holds on a white row, with a soft edge (black 14 %,
  /// r size/40 + 0.6, size/60 + 0.3 down).
  static func appIcon(_ image: NSImage?, size: CGFloat, origin: CGPoint, dark: Bool, appearance: NSAppearance, scale: CGFloat) -> CALayer {
    let group = StillLayer()
    group.frame = CGRect(origin: origin, size: CGSize(width: size, height: size))
    group.shadowColor = NSColor.black.cgColor
    group.shadowOpacity = 0.14
    group.shadowRadius = size / 40 + 0.6
    group.shadowOffset = CGSize(width: 0, height: (size / 60 + 0.3) * PreviewShadow.down)
    let plateSize = size * 0.8
    let plate = StillLayer()
    Shapes.fill(plate, CGRect(x: (size - plateSize) / 2, y: (size - plateSize) / 2, width: plateSize, height: plateSize), radius: plateSize * 0.225)
    plate.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.92 : 1).cgColor
    group.addSublayer(plate)
    if let image {
      let picture = StillLayer()
      picture.frame = CGRect(x: 0, y: 0, width: size, height: size)
      picture.contents = PreviewInk.picture(image, points: CGSize(width: size, height: size), appearance: appearance, scale: scale)
      picture.contentsGravity = .resize
      picture.minificationFilter = .trilinear
      group.addSublayer(picture)
    }
    return group
  }
}

/// While macOS's real default-browser prompt is up, over the preview (SetupPreviewOverlays.swift's `MacOSAskingOverlay`,
/// `SetupPreviewSpec.Overlay.macOSAsking`): the window dimmed (black 35 % dark / 18 % light, in its 16 pt corners; the
/// window under it blurs, `PreviewWindow`) and in its middle a capsule 54 pt high, 24 pt in (ink dark / paper light,
/// a 1 pt line of primary at 10 % inside its edge, a shadow of black 40 % / 18 %, r16, 6 down): a 22 pt spinner (72 % of
/// a circle, a 3 pt round line in mandarin, one turn a second, still with Reduce Motion), 12 pt, "Answer macOS’s prompt"
/// (22 pt semibold, white 92 % / black 85 %). Its frame is the preview window's; sizes are the window's, scaled.
@MainActor
final class MacOSAskingOverlay: NSView {
  static let text = "Answer macOS’s prompt"
  private let dim = StillLayer()
  private let capsuleShadow = StillLayer()
  private let capsule = StillLayer()
  private let border = StillShapeLayer()
  private let canvas = PreviewCanvas()
  private let spinner = StillShapeLayer()
  private var label: CALayer?
  private var drawnKey = ""

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    for part in [dim, capsuleShadow, capsule, border] { layer?.addSublayer(part) }
    addSubview(canvas)
    spinner.fillColor = nil
    spinner.lineCap = .round
    spinner.strokeStart = 0
    spinner.strokeEnd = 0.72
    canvas.content.addSublayer(spinner)
    // Reduce Motion turned on or off while it shows (`@Environment(\.accessibilityReduceMotion)` follows it at once).
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  @objc private func displayOptionsChanged() { spin() }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    spin()
  }

  /// Drawn for the window at `scale` (`ink` pixels per window point).
  func update(scale: CGFloat, ink: CGFloat) {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let window = SetupPreviewSpec.windowSize
    // text-size: intro
    let font = NSFont.systemFont(ofSize: 22, weight: .semibold)
    let ink22 = dark ? NSColor.white.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.85)
    let key = "\(ink)|\(dark)"
    let drawn = PreviewInk.text(Self.text, font: font, color: ink22, appearance: appearance, scale: ink)
    let textSize = drawn?.size ?? .zero
    // In window points: the capsule round the spinner and the words, in the window's middle.
    let width = 24 + 22 + 12 + textSize.width + 24
    let pill = CGRect(x: (window.width - width) / 2, y: (window.height - 54) / 2, width: width, height: 54)
    let s = scale
    let viewPill = CGRect(x: pill.minX * s, y: pill.minY * s, width: pill.width * s, height: pill.height * s)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.cornerRadius = 16 * s
    dim.frame = bounds
    dim.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.35 : 0.18).cgColor
    let path = CGPath(roundedRect: viewPill, cornerWidth: viewPill.height / 2, cornerHeight: viewPill.height / 2, transform: nil)
    capsuleShadow.frame = bounds
    capsuleShadow.shadowPath = path
    capsuleShadow.shadowColor = NSColor.black.cgColor
    capsuleShadow.shadowOpacity = dark ? 0.4 : 0.18
    capsuleShadow.shadowRadius = 16 * s
    capsuleShadow.shadowOffset = CGSize(width: 0, height: 6 * s * PreviewShadow.down)
    // A capsule: the layer's own background in Core Animation's continuous corner (Shapes.fill).
    Shapes.fill(capsule, viewPill, radius: viewPill.height / 2)
    capsule.backgroundColor = (dark ? SetupColors.ink : SetupColors.paper).cgColor
    // `strokeBorder`: the line inside the edge.
    let inner = viewPill.insetBy(dx: 0.5 * s, dy: 0.5 * s)
    border.frame = bounds
    border.path = CGPath(roundedRect: inner, cornerWidth: inner.height / 2, cornerHeight: inner.height / 2, transform: nil)
    border.fillColor = nil
    border.lineWidth = s
    border.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
    canvas.frame = bounds
    canvas.scale = s
    let box = CGRect(x: pill.minX + 24, y: pill.midY - 11, width: 22, height: 22)
    spinner.bounds = CGRect(x: 0, y: 0, width: 22, height: 22)
    spinner.position = CGPoint(x: box.midX, y: box.midY)
    // A circle, trimmed: from 3 o'clock, clockwise on screen.
    let circle = CGMutablePath()
    circle.addArc(center: CGPoint(x: 11, y: 11), radius: 11, startAngle: 0, endAngle: 2 * .pi, clockwise: false)
    spinner.path = circle
    spinner.lineWidth = 3
    spinner.strokeColor = SetupColors.accent.cgColor(in: appearance)
    if key != drawnKey {
      drawnKey = key
      label?.removeFromSuperlayer()
      label = drawn?.layer(origin: .zero)
      if let label { canvas.content.addSublayer(label) }
    }
    label?.frame.origin = CGPoint(x: box.maxX + 12, y: pill.midY - textSize.height / 2)
    CATransaction.commit()
    spin()
  }

  /// One turn a second, on the clock (its angle set by the time of day), still with Reduce Motion.
  private func spin() {
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window == nil {
      spinner.removeAnimation(forKey: "spin")
      return
    }
    guard spinner.animation(forKey: "spin") == nil else { return }
    let turn = CABasicAnimation(keyPath: "transform.rotation.z")
    turn.fromValue = 0
    turn.toValue = 2 * CGFloat.pi
    turn.duration = 1  // motion: as designed — a loop, one turn a second on the clock
    turn.repeatCount = .infinity
    turn.timingFunction = CAMediaTimingFunction(name: .linear)
    turn.timeOffset = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
    turn.isRemovedOnCompletion = false
    spinner.add(turn, forKey: "spin")
  }
}

/// The Mac's Dock along the preview window's foot (SetupPreviewOverlays.swift's `PreviewDock`, Pick your icon): a few of
/// the Mac's own apps (the ones it has), a divider, then Dew in the icon picked, running (its dot), with its name over it in
/// the Dock's bubble; on our glass (30 pt corners, the frame's fill at 55 %, a 1 pt edge, a soft shadow), 18 pt above the
/// window's foot. Light or dark with the preview, the icon's Dark picture in Dark. In window points, scaled with it.
@MainActor
final class PreviewDock: NSView {
  private let panel = PreviewGlassPane()
  private let label = PreviewGlassPane(glass: false)
  /// Over Dew's tile, for E2E (`setup.preview.dockIcon`), never hit.
  private let iconProbe = PreviewFlipped()
  /// Its neighbors, by bundle id.
  private static let neighbors = ["com.apple.finder", "com.apple.mail", "com.apple.MobileSMS", "com.apple.iCal", "com.apple.Notes"]
  private static let tile: CGFloat = 76
  private static let gap: CGFloat = 2

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    addSubview(panel)
    addSubview(label)
    addSubview(iconProbe)
    ViewAnchors.tag(self, "setup.preview.dock")
    ViewAnchors.tag(iconProbe, "setup.preview.dockIcon")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func update(icon: String, scale: CGFloat, ink: CGFloat, animation: Animation?) {
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let choice = AppIconController.Choice(rawValue: icon) ?? .dew
    let apps = Self.neighbors.compactMap { SetupAppIcon.image(at: NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)) }
    let tile = Self.tile, gap = Self.gap
    // The tiles, then the divider (1 pt, 8 pt either side) and Dew's.
    let tilesWidth = CGFloat(apps.count) * (tile + gap) + 8 + 1 + 8 + gap + tile
    let width = 10 + tilesWidth + 10, height = 6 + tile + 12
    let window = SetupPreviewSpec.windowSize
    let rect = CGRect(x: (window.width - width) / 2, y: window.height - 18 - height, width: width, height: height)
    panel.style(cornerRadius: 30, fill: (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.98, alpha: 1)).withAlphaComponent(0.55),
                shadow: PreviewGlassPane.Shadow(opacity: 0.25, radius: 24, y: 8))
    panel.place(rect, scale: scale, animation: animation)
    let dewX = 10 + CGFloat(apps.count) * (tile + gap) + 8 + 1 + 8 + gap
    iconProbe.frame = CGRect(x: (rect.minX + dewX) * scale, y: (rect.minY + 6) * scale, width: tile * scale, height: tile * scale)
    panel.draw(ink: ink, appearance: appearance) { content, _ in
      let edge = StillShapeLayer()
      edge.frame = CGRect(origin: .zero, size: rect.size)
      edge.path = SetupLayers.border(CGRect(origin: .zero, size: rect.size), radius: 30, lineWidth: 1)
      edge.fillColor = nil
      edge.strokeColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.12).cgColor
      edge.lineWidth = 1
      content.addSublayer(edge)
      for (k, image) in apps.enumerated() {
        content.addSublayer(Self.picture(image, frame: CGRect(x: 10 + CGFloat(k) * (tile + gap), y: 6, width: tile, height: tile)))
      }
      let divider = StillLayer()
      divider.frame = CGRect(x: 10 + CGFloat(apps.count) * (tile + gap) + 8, y: 6 + (tile - 52) / 2, width: 1, height: 52)
      divider.backgroundColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.18).cgColor
      content.addSublayer(divider)
      if let image = choice.image(dark: dark) {
        content.addSublayer(Self.picture(image, frame: CGRect(x: dewX, y: 6, width: tile, height: tile)))
      }
      let dot = StillShapeLayer()
      dot.frame = CGRect(x: dewX + tile / 2 - 2.5, y: 6 + tile + 7 - 2.5, width: 5, height: 5)
      dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 5, height: 5), transform: nil)
      dot.fillColor = (dark ? NSColor.white.withAlphaComponent(0.85) : NSColor.black.withAlphaComponent(0.7)).cgColor
      content.addSublayer(dot)
    }
    // "Dew" over its tile, in the Dock's name bubble (17 pt medium, 14 pt in, 30 tall), 40 pt above the tile's top.
    // text-size: intro
    let name = PreviewInk.text("Dew", font: .systemFont(ofSize: 17, weight: .medium),
                                   color: dark ? NSColor.white.withAlphaComponent(0.92) : NSColor.black.withAlphaComponent(0.85),
                                   appearance: appearance, scale: ink)
    let labelWidth = 14 + (name?.size.width ?? 0) + 14
    label.style(cornerRadius: 15, fill: (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.97, alpha: 1)).withAlphaComponent(0.9),
                shadow: PreviewGlassPane.Shadow(opacity: 0.2, radius: 8, y: 3))
    label.place(CGRect(x: rect.minX + dewX + tile / 2 - labelWidth / 2, y: rect.minY + 6 - 40, width: labelWidth, height: 30), scale: scale,
                animation: animation)
    label.draw(ink: ink, appearance: appearance) { content, _ in
      if let name { content.addSublayer(name.layer(origin: CGPoint(x: 14, y: 15 - name.size.height / 2))) }
    }
  }

  private static func picture(_ image: NSImage, frame: CGRect) -> CALayer {
    let layer = StillLayer()
    layer.frame = frame
    layer.contents = image
    layer.contentsGravity = .resize
    layer.minificationFilter = .trilinear
    return layer
  }
}

/// Browse in peace's spam ad (SetupAdDemoPage.swift's `PreviewAdBanner`, `PreviewAdSpray`, `PreviewTart`): its picture,
/// the tarts', and the burst on Core Animation: it blows up like a balloon (wider and taller in turn, faster as it fills,
/// a strain before it goes), pops, and its bits fly from its outline with a ring swelling out, fading.
@MainActor
enum PreviewAdBurst {
  static let size = CGSize(width: 556 - 2 * 28, height: 150)
  private static let red = NSColor(srgbRed: 0.86, green: 0.1, blue: 0.12, alpha: 1)
  private static var banners: [CGFloat: CGImage] = [:]
  private static var tarts: [CGFloat: CGImage] = [:]

  private static func image(_ size: CGSize, scale: CGFloat, _ draw: @escaping (CGRect) -> Void) -> CGImage? {
    let image = NSImage(size: size, flipped: true) { rect in draw(rect); return true }
    var rect = CGRect(origin: .zero, size: CGSize(width: size.width * scale, height: size.height * scale))
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(rect.width), pixelsHigh: Int(rect.height), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    guard let rep else { return image.cgImage(forProposedRect: &rect, context: nil, hints: nil) }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: CGRect(origin: .zero, size: size))
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
  }

  /// The banner: yellow, a dashed red edge, the aubergine, the shouting and the fine print that says it's fake.
  static func banner(scale: CGFloat) -> CGImage? {
    if let cached = banners[scale] { return cached }
    let made = image(size, scale: scale) { rect in
      let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
      NSGradient(colors: [NSColor(srgbRed: 1, green: 0.93, blue: 0.2, alpha: 1), NSColor(srgbRed: 1, green: 0.8, blue: 0.1, alpha: 1)])?
        .draw(in: shape, angle: 90)
      red.setStroke()
      shape.lineWidth = 3
      shape.setLineDash([9, 5], count: 2, phase: 0)
      shape.stroke()
      func text(_ string: String, _ font: NSFont, _ color: NSColor, at point: CGPoint) -> CGFloat {
        let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        attributed.draw(at: point)
        return attributed.size().height
      }
      NSGraphicsContext.saveGraphicsState()
      let transform = NSAffineTransform()
      transform.translateX(by: 18 + 40, yBy: rect.midY)
      transform.rotate(byDegrees: -14)
      transform.concat()
      // text-size: intro
      _ = text("🍆", .systemFont(ofSize: 62), .black, at: CGPoint(x: -40, y: -40))
      NSGraphicsContext.restoreGraphicsState()
      var y: CGFloat = 20
      let x: CGFloat = 18 + 80 + 16
      // text-size: intro
      y += text("MIRACLE ENLARGEMENT", .systemFont(ofSize: 21, weight: .black), red, at: CGPoint(x: x, y: y)) + 3
      // text-size: intro
      y += text("Doctors HATE this one weird trick", .systemFont(ofSize: 13.5, weight: .semibold), NSColor.black.withAlphaComponent(0.8),
                at: CGPoint(x: x, y: y)) + 5
      // text-size: intro
      y += text("+3 inches in 7 days!*", .systemFont(ofSize: 16, weight: .heavy), .black, at: CGPoint(x: x, y: y)) + 5
      // text-size: intro
      let claim = NSAttributedString(string: "CLAIM NOW »", attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .black),
                                                                         .foregroundColor: NSColor.white])
      let capsule = CGRect(x: x, y: y, width: claim.size().width + 24, height: 26)
      red.setFill()
      NSBezierPath(roundedRect: capsule, xRadius: 13, yRadius: 13).fill()
      claim.draw(at: CGPoint(x: capsule.minX + 12, y: capsule.midY - claim.size().height / 2))
      // text-size: intro
      _ = text("*of screen. This ad is fake.", .systemFont(ofSize: 9.5), NSColor.black.withAlphaComponent(0.55),
               at: CGPoint(x: capsule.maxX + 10, y: capsule.midY - 6))
      // text-size: intro
      let ad = NSAttributedString(string: "AD", attributes: [.font: NSFont.systemFont(ofSize: 8.5, weight: .bold),
                                                            .foregroundColor: NSColor.black.withAlphaComponent(0.5)])
      let tag = CGRect(x: rect.maxX - 6 - ad.size().width - 8, y: 6, width: ad.size().width + 8, height: ad.size().height + 2)
      NSColor.white.withAlphaComponent(0.7).setFill()
      NSBezierPath(roundedRect: tag, xRadius: 3, yRadius: 3).fill()
      ad.draw(at: CGPoint(x: tag.minX + 4, y: tag.minY + 1))
    }
    banners[scale] = made
    return made
  }

  /// A pastel de nata from above: the crust's ring, the custard and its scorched spots.
  static func tart(scale: CGFloat) -> CGImage? {
    if let cached = tarts[scale] { return cached }
    let made = image(CGSize(width: 92, height: 92), scale: scale) { rect in
      NSColor(srgbRed: 0.78, green: 0.5, blue: 0.24, alpha: 1).setFill()
      NSBezierPath(ovalIn: rect).fill()
      NSColor(srgbRed: 0.99, green: 0.84, blue: 0.42, alpha: 1).setFill()
      NSBezierPath(ovalIn: rect.insetBy(dx: 9, dy: 9)).fill()
      NSColor(srgbRed: 0.42, green: 0.22, blue: 0.08, alpha: 0.55).setFill()
      for (dx, dy, d) in [(-10.0, -8.0, 16.0), (12, 4, 12), (-2, 14, 10), (9, -14, 8)] {
        NSBezierPath(ovalIn: CGRect(x: rect.midX + dx - d / 2, y: rect.midY + dy - d / 2, width: d, height: d)).fill()
      }
    }
    tarts[scale] = made
    return made
  }

  /// The burst on `banner`, at the app's lengths (`Motion.duration`): swell, strain, pop; then the spray.
  static func play(on banner: CALayer) {
    let inflate = PreviewAdPage.inflate, pop = PreviewAdPage.pop
    let total = inflate + pop + 0.2
    func times(_ parts: [Double]) -> [NSNumber] {
      var t = 0.0
      return [0] + parts.map { t += $0; return NSNumber(value: t / total) }
    }
    let scaleX = CAKeyframeAnimation(keyPath: "transform.scale.x")
    scaleX.values = [1, 1.08, 1.05, 1.11, 1.16, 1.2, 1.2]
    scaleX.keyTimes = times([inflate * 0.25, inflate * 0.15, inflate * 0.25, inflate * 0.35, pop, 0.2])
    let scaleY = CAKeyframeAnimation(keyPath: "transform.scale.y")
    scaleY.values = [1, 1.05, 1.11, 1.14, 1.3, 1.42, 1.42]
    scaleY.keyTimes = scaleX.keyTimes
    // It strains just before it goes.
    let tilt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
    tilt.values = [0, 0, -1.6, 1.6, -1.2, 0.6, 0.6].map { $0 * .pi / 180 }
    tilt.keyTimes = times([inflate * 0.6, inflate * 0.1, inflate * 0.1, inflate * 0.1, inflate * 0.1, pop + 0.2])
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [1, 1, 0, 0]
    fade.keyTimes = times([inflate, pop, 0.2])
    let group = CAAnimationGroup()
    group.animations = [scaleX, scaleY, tilt, fade]
    group.duration = Motion.duration(total)
    group.fillMode = .forwards
    group.isRemovedOnCompletion = false
    group.timingFunction = CAMediaTimingFunction(name: .easeIn)
    banner.add(group, forKey: "dew.setup.adBurst")
    spray(from: banner, after: Motion.duration(inflate + pop / 2))
  }

  /// The ring and sixteen drops in fixed directions from the popped balloon's outline, fading as they spread.
  private static func spray(from banner: CALayer, after delay: Double) {
    guard let parent = banner.superlayer else { return }
    let center = CGPoint(x: banner.frame.midX, y: banner.frame.midY)
    let edge = CGSize(width: size.width * 1.16 / 2, height: size.height * 1.3 / 2)
    let colors = [NSColor(srgbRed: 1, green: 0.86, blue: 0.15, alpha: 1), red, .white, NSColor(srgbRed: 1, green: 0.75, blue: 0.1, alpha: 1),
                  NSColor(srgbRed: 0.55, green: 0.3, blue: 0.75, alpha: 1)]
    let spray = Motion.duration(PreviewAdPage.spray)
    // On the layers' clock (Slow motion slows the window's, `DeveloperSpeed`).
    let begin = parent.convertTime(CACurrentMediaTime(), from: nil) + delay
    var layers: [CALayer] = []
    let ring = CAShapeLayer()
    ring.frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    ring.path = CGPath(ellipseIn: CGRect(origin: .zero, size: size).insetBy(dx: 1.5, dy: 1.5), transform: nil)
    ring.fillColor = nil
    ring.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
    ring.lineWidth = 3
    ring.opacity = 0
    let ringScale = CABasicAnimation(keyPath: "transform.scale")
    ringScale.fromValue = 1.3
    ringScale.toValue = 2.2
    let ringFade = CABasicAnimation(keyPath: "opacity")
    ringFade.fromValue = 1
    ringFade.toValue = 0
    let ringGroup = CAAnimationGroup()
    ringGroup.animations = [ringScale, ringFade]
    // motion: begin and spray are Motion.duration(…) of the designed lengths (`play`, above)
    ringGroup.beginTime = begin
    // motion: as above
    ringGroup.duration = spray
    ringGroup.timingFunction = CAMediaTimingFunction(name: .easeOut)
    ring.add(ringGroup, forKey: "spray")
    parent.addSublayer(ring)
    layers.append(ring)
    for index in 0..<16 {
      let angle = (Double(index) * 22.5 + (index.isMultiple(of: 2) ? 7 : -5)) * .pi / 180
      let distance: CGFloat = index.isMultiple(of: 3) ? 90 : 60
      let d: CGFloat = index.isMultiple(of: 2) ? 20 : 14
      let drop = CALayer()
      drop.bounds = CGRect(x: 0, y: 0, width: d, height: d)
      drop.cornerRadius = d / 2
      drop.backgroundColor = colors[index % colors.count].cgColor
      drop.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
      drop.borderWidth = 0.5
      drop.opacity = 0
      let start = CGPoint(x: center.x + cos(angle) * edge.width, y: center.y + sin(angle) * edge.height)
      let end = CGPoint(x: center.x + cos(angle) * (edge.width + distance * 1.4), y: center.y + sin(angle) * (edge.height + distance))
      drop.position = end
      let move = CABasicAnimation(keyPath: "position")
      move.fromValue = NSValue(point: start)
      move.toValue = NSValue(point: end)
      let shrink = CABasicAnimation(keyPath: "transform.scale")
      shrink.fromValue = 1
      shrink.toValue = 0.5
      let fade = CAKeyframeAnimation(keyPath: "opacity")
      fade.values = [1, 0.75, 0]
      fade.keyTimes = [0, 0.5, 1]
      let group = CAAnimationGroup()
      group.animations = [move, shrink, fade]
      // motion: begin and spray are Motion.duration(…) of the designed lengths (`play`, above)
      group.beginTime = begin
      // motion: as above
      group.duration = spray
      group.timingFunction = CAMediaTimingFunction(name: .easeOut)
      drop.add(group, forKey: "spray")
      parent.addSublayer(drop)
      layers.append(drop)
    }
    // Gone with the spray.
    let made = layers
    Task { @MainActor in
      // motion: not a move: the spray's layers go once it has played (its Motion lengths, above)
      try? await Task.sleep(for: .seconds(delay + spray + 0.05))
      for layer in made { layer.removeFromSuperlayer() }
    }
  }
}
