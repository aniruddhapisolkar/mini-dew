import AppKit
import DewCore

/// The app's name for the member card's statics that shared code reads (the card itself is `MemberCardView`).
@MainActor
enum MemberCard {
  static let size = CGSize(width: 256, height: 424)
  /// The notches' radius.
  static let notch: CGFloat = 15
  /// The most the card turns, either way, about each axis.
  static let maxTilt = 13.0
  /// The tint's opacity over the window's glass (peach in light, carbon in dark).
  static let frostTint = (light: 0.86, dark: 0.66)

  /// The name on the card: the profile's name, else the part of its email before "@", else "friend".
  static func name(for profile: DewAccount.Profile?) -> String {
    let name = profile?.name.trimmingCharacters(in: .whitespaces) ?? ""
    if !name.isEmpty { return name }
    return profile?.email.split(separator: "@").first.map(String.init) ?? "friend"
  }

  /// "<Name>'s Dew member card.png", with no "/" or ":" (they can't be in a file name).
  static func fileName(for name: String) -> String {
    var safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
      .trimmingCharacters(in: .whitespaces)
    // Never a hidden file, and well within a file name's 255 bytes.
    while safe.hasPrefix(".") { safe = String(safe.dropFirst()).trimmingCharacters(in: .whitespaces) }
    while safe.utf8.count > 200 { safe.removeLast() }
    safe = safe.trimmingCharacters(in: .whitespaces)
    return safe.isEmpty ? "My Dew member card.png" : "\(safe)'s Dew member card.png"
  }

  /// `fileName` in `folder`, as "… (2).png", "… (3).png" when it's taken.
  static func freeURL(in folder: URL, fileName: String) -> URL {
    let base = (fileName as NSString).deletingPathExtension
    var url = folder.appendingPathComponent(fileName)
    var n = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = folder.appendingPathComponent("\(base) (\(n)).png")
      n += 1
    }
    return url
  }
}

// MARK: - The card

/// The member card (DewCore/Onboarding/MemberCard.swift's `MemberCard`, in AppKit and Core Animation; Welcome's right
/// side, and Settings › Account's left): a ticket with its four corners notched, tinted Dew's peach in light
/// and carbon in dark. A window leads at the top, always the same size, in one of two shapes (the 8-bit arch or the
/// ticket) over one of eight pixel landscapes, with the person's pixel mascot in it; its pet name is a sticker stuck
/// askew on the window's bottom-left corner. Their name sits under the window, then a rubber stamp of when they
/// joined and the app icon they picked. Mascot, landscape and shape come from their user id (`MemberMascot.look(for:)`).
/// The card is drawn into one picture (`MemberCard.picture`): its look changes only with what it shows and the Mac's look. It tilts
/// toward the pointer anywhere over this view (the edge nearest the pointer coming forward, lifted 2.5 %) and settles
/// flat when the pointer leaves (not under Reduce Motion or with animations off), a spring of 0.35 s at 0.8; its soft
/// shadow falls downward only, moving away from the pointer and growing as it lifts.
@MainActor
final class MemberCardView: NSView {
  struct Content: Equatable {
    var name: String
    var memberSince: Date?
    /// Its mascot, landscape and window shape (`MemberMascot.look(for:)`).
    var look: MemberLook
  }

  private(set) var content: Content
  /// Snapshots only: held tilted toward this point (−1…1 from the area's center, y down), lifted.
  var fixedTilt: CGPoint? { didSet { applyTilt(animated: false) } }
  /// Whether it tilts toward the pointer (snapshots hold it still).
  var followsPointer = true
  /// E2E ids' first word: `<idPrefix>.memberName`, `<idPrefix>.mascot.<key>`.
  let idPrefix: String
  private let tracksWholeArea: Bool
  private let container = CALayer()
  private let deep = CALayer()
  private let deepMask = CAShapeLayer()
  private let picture = CALayer()
  private let nameProbe = Probe()
  private let mascotProbe = Probe()
  private let landscapeProbe = Probe()
  private let windowProbe = Probe()
  private var pointer = CGPoint.zero
  private var lifted = false
  private var tracking: NSTrackingArea?
  /// The turn and lift shown, on the card's spring (the curve of `.spring(response: 0.35, dampingFraction: 0.8)`).
  private var spring = MemberCardSpring()
  private var link: CADisplayLink?
  private var drawnKey: String?
  private var logoObservation: StateObservation?

  final class Probe: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  /// `tracksWholeArea`: it tilts toward the pointer anywhere over this view (Welcome's right-hand side); else over the
  /// card only (Settings).
  init(content: Content, idPrefix: String, tracksWholeArea: Bool = true) {
    self.content = content
    self.idPrefix = idPrefix
    self.tracksWholeArea = tracksWholeArea
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = false
    for l in [container, deep, picture] { l.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()] }
    deep.shadowColor = NSColor.black.cgColor
    deep.shadowOffset = .zero
    deep.shadowRadius = 18
    deepMask.fillRule = .evenOdd
    deep.mask = deepMask
    picture.contentsGravity = .resize
    picture.minificationFilter = .trilinear
    container.addSublayer(deep)
    container.addSublayer(picture)
    layer?.addSublayer(container)
    addSubview(nameProbe)
    addSubview(mascotProbe)
    addSubview(landscapeProbe)
    addSubview(windowProbe)
    tagProbes()
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    updateAccessibility()
    logoObservation = StateObservation(value: { SetupLogo.shown }, changed: { [weak self] _ in
      self?.drawnKey = nil
      self?.needsLayout = true
    })
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override var intrinsicContentSize: NSSize { MemberCard.size }

  func update(_ new: Content) {
    guard new != content else { return }
    let lookChanged = new.look != content.look
    content = new
    if lookChanged { tagProbes() }
    updateAccessibility()
    drawnKey = nil
    needsLayout = true
  }

  private func tagProbes() {
    ViewAnchors.tag(nameProbe, "\(idPrefix).memberName")
    ViewAnchors.tag(mascotProbe, "\(idPrefix).mascot.\(content.look.mascot)")
    ViewAnchors.tag(landscapeProbe, "\(idPrefix).landscape.\(content.look.landscape.rawValue)")
    ViewAnchors.tag(windowProbe, "\(idPrefix).window.\(content.look.window.rawValue)")
  }

  private func updateAccessibility() {
    var parts = [content.name, MemberMascot.accessibilityLabel(content.look.mascot)]
    if let since = content.memberSince { parts.append("Member since \(MemberCard.sinceText(since))") }
    parts.append("Dew")
    setAccessibilityLabel(parts.joined(separator: ", "))
  }

  private var cardRect: CGRect {
    CGRect(x: (bounds.width - MemberCard.size.width) / 2, y: (bounds.height - MemberCard.size.height) / 2,
           width: MemberCard.size.width, height: MemberCard.size.height)
  }

  private var tilts: Bool { Motion.animationsAllowed && !Motion.reduceMotion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  override func layout() {
    super.layout()
    let card = cardRect
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    container.bounds = CGRect(origin: .zero, size: MemberCard.size)
    container.position = CGPoint(x: card.midX, y: card.midY)
    let margin = MemberCard.pictureMargin
    picture.frame = CGRect(origin: .zero, size: MemberCard.size).insetBy(dx: -margin, dy: -margin)
    deep.frame = CGRect(origin: .zero, size: MemberCard.size)
    let outside = CGMutablePath()
    outside.addRect(deep.bounds.insetBy(dx: -70, dy: -70))
    outside.addPath(MemberCard.ticketPath(CGRect(origin: .zero, size: MemberCard.size)))
    deepMask.frame = deep.bounds
    deepMask.path = outside
    CATransaction.commit()
    let dark = isDark
    let scale = window?.backingScaleFactor ?? 2
    let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    let key = "\(content.name)|\(content.memberSince?.timeIntervalSince1970 ?? -1)|\(content.look)|\(dark)|\(scale)|\(reduceTransparency)|\(SetupLogo.shown)"
    if key != drawnKey {
      drawnKey = key
      picture.contents = MemberCard.picture(content, dark: dark, still: false, reduceTransparency: reduceTransparency, scale: scale,
                                            logo: SetupLogo.image())
      picture.contentsScale = scale
    }
    let parts = MemberCard.parts(content)
    nameProbe.frame = parts.name.offsetBy(dx: card.minX, dy: card.minY)
    mascotProbe.frame = parts.mascot.offsetBy(dx: card.minX, dy: card.minY)
    landscapeProbe.frame = parts.window.offsetBy(dx: card.minX, dy: card.minY)
    windowProbe.frame = parts.window.offsetBy(dx: card.minX, dy: card.minY)
    // Where the spring is now (a layout pass mid-motion never cuts it short; the shadow's ink follows the look).
    showTilt()
  }

  private var isDark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  // MARK: Tilt

  /// The card's turn and lift go to where the pointer puts them: on the card's spring when `animated` (and animations
  /// are on), else at once.
  private func applyTilt(animated: Bool) {
    let target = MemberCardSpring.State(tilt: fixedTilt ?? (tilts && lifted ? pointer : .zero),
                                            lift: fixedTilt != nil || (tilts && lifted) ? 1 : 0)
    guard animated, AnimationPolicy.app.enabled else {
      spring.snap(to: target)
      stopLink()
      showTilt()
      return
    }
    // A change mid-motion carries on from where the card is now, at its speed.
    spring.advance(to: CACurrentMediaTime())
    spring.target = target
    if spring.settled {
      stopLink()
      showTilt()
    } else if link == nil {
      let made = displayLink(target: MemberCardLink(self), selector: #selector(MemberCardLink.tick(_:)))
      made.add(to: .main, forMode: .common)
      link = made
    }
  }

  fileprivate func frameTick(_ link: CADisplayLink) {
    spring.advance(to: link.targetTimestamp)
    if spring.settled {
      stopLink()
    }
    showTilt()
  }

  private func stopLink() {
    link?.invalidate()
    link = nil
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      // Off screen it can't tick: it shows where it was going.
      spring.snap(to: spring.target)
      stopLink()
      showTilt()
    }
  }

  /// The card at the spring's turn and lift now, and its soft shadow, drawn for that `tilt` and `lift` (the spring
  /// moves those two values; everything else follows from them each frame).
  private func showTilt() {
    let tilt = spring.now.tilt, lift = spring.now.lift
    let size = MemberCard.size
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    container.transform = MemberCard.tiltTransform(tilt: tilt, lift: lift)
    // From 30 pt below its top, 14 pt in from each side, so none shows above it; away from the pointer as it lifts.
    let w = (size.width - 28) * (1 + 0.04 * lift), h = (size.height - 24) * (1 + 0.04 * lift)
    let center = CGPoint(x: size.width / 2 - tilt.x * 10, y: size.height / 2 + 18 + 10 + 14 * lift - 4 * tilt.y)
    let rect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
    deep.shadowPath = Shapes.continuous(rect, radius: 20)
    deep.shadowOpacity = Float((isDark ? 0.55 : 0.16) * (0.55 + 0.3 * lift))
    CATransaction.commit()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    tracking = nil
    guard followsPointer else { return }
    var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways]
    if tracksWholeArea { options.insert(.inVisibleRect) }
    // Pointer action: none — a look: the member card tilts toward the pointer.
    let area = NSTrackingArea(rect: tracksWholeArea ? .zero : cardRect, options: options, owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — a look: the member card tilts toward the pointer.
  override func mouseMoved(with event: NSEvent) { follow(event) }
  // Pointer action: none — a look: the member card tilts toward the pointer.
  override func mouseEntered(with event: NSEvent) { follow(event) }
  // Pointer action: none — a look: the member card settles flat.
  override func mouseExited(with event: NSEvent) {
    guard tilts, followsPointer, fixedTilt == nil, lifted else { return }
    pointer = .zero
    lifted = false
    applyTilt(animated: true)
  }

  private func follow(_ event: NSEvent) {
    guard tilts, followsPointer, fixedTilt == nil else { return }
    let at = convert(event.locationInWindow, from: nil)
    let area = tracksWholeArea ? bounds : cardRect
    let w = max(area.width / 2, 1), h = max(area.height / 2, 1)
    pointer = CGPoint(x: min(1, max(-1, (at.x - area.midX) / w)), y: min(1, max(-1, (at.y - area.midY) / h)))
    lifted = true
    applyTilt(animated: true)
  }
}

/// The display link's target (a link holds its target strongly; this one holds the card weakly).
@MainActor
private final class MemberCardLink: NSObject {
  weak var view: MemberCardView?
  init(_ view: MemberCardView) { self.view = view }
  @objc func tick(_ link: CADisplayLink) { view?.frameTick(link) }
}

/// The card's turn (`tilt`, −1…1 each way) and lift (0…1) on a spring: the curve of
/// `.spring(response: 0.35, dampingFraction: 0.8)` under `Motion.scaled`, a damped spring of mass 1 (stiffness (2π /
/// 0.35)², damping 4π · 0.8 / 0.35) run at `1 / Motion.effectiveFactor` speed. A new target mid-motion keeps the values
/// and their speed; each value moves on its own, stepped exactly (the spring's closed form) to each frame's time.
@MainActor
struct MemberCardSpring {
  struct State: Equatable {
    var tilt: CGPoint = .zero
    var lift: CGFloat = 0
  }

  private(set) var now = State()
  var target = State()
  /// Per second: the tilt's x and y, and the lift.
  private var velocity = (x: 0.0, y: 0.0, lift: 0.0)
  private var time: CFTimeInterval?

  static let response = 0.35
  static let dampingFraction = 0.8

  /// Within a thousandth of the target, nearly still: the motion is over (a thousandth of 13° is 0.013°).
  var settled: Bool {
    abs(now.tilt.x - target.tilt.x) < 1e-3 && abs(now.tilt.y - target.tilt.y) < 1e-3 && abs(now.lift - target.lift) < 1e-3
      && abs(velocity.x) < 1e-2 && abs(velocity.y) < 1e-2 && abs(velocity.lift) < 1e-2
  }

  mutating func snap(to state: State) {
    target = state
    now = state
    velocity = (0, 0, 0)
    time = nil
  }

  /// The values at `to` (a frame's time): the spring run from the last step's time.
  /// At rest it only notes the time, so a new target's motion starts from the moment it was set.
  mutating func advance(to t: CFTimeInterval) {
    let last = time
    // A frame's time is ahead of now (the link steps to when its frame shows): never step the same stretch twice.
    time = max(t, last ?? t)
    guard let last, !settled else { return }
    let factor = Motion.effectiveFactor
    let dt = max(0, t - last) / (factor > 0 ? factor : 1)
    guard dt > 0 else { return }
    (now.tilt.x, velocity.x) = Self.step(now.tilt.x, velocity.x, toward: target.tilt.x, dt)
    (now.tilt.y, velocity.y) = Self.step(now.tilt.y, velocity.y, toward: target.tilt.y, dt)
    (now.lift, velocity.lift) = Self.step(now.lift, velocity.lift, toward: target.lift, dt)
    if settled {
      now = target
      velocity = (0, 0, 0)
    }
  }

  /// The underdamped spring's closed form: `value` with `speed` after `dt` seconds toward `target`.
  private static func step(_ value: CGFloat, _ speed: Double, toward target: CGFloat, _ dt: Double) -> (CGFloat, Double) {
    let w0 = 2 * Double.pi / response, zeta = dampingFraction
    let a = zeta * w0, wd = w0 * (1 - zeta * zeta).squareRoot()
    let x0 = Double(value - target), v0 = speed
    let e = exp(-a * dt), c = cos(wd * dt), s = sin(wd * dt)
    let x = e * (x0 * c + (v0 + a * x0) / wd * s)
    let v = e * (v0 * c - (a * v0 + w0 * w0 * x0) / wd * s)
    return (target + CGFloat(x), v)
  }
}

extension MemberCard {
  /// The card's turn and lift (`scaleEffect(1 + 0.025 · lift)`, then `rotation3DEffect` about y by −x · 13°, then about
  /// x by y · 13°, each at perspective 0.45), about the card's middle. Each `rotation3DEffect` is a flat projection
  /// (SwiftUI's `ProjectionTransform`, 3 × 3): the second turns the first's flattened picture, so the two are
  /// concatenated flattened, in that order, not as one 3D rotation (at a corner's full tilt that differs by about
  /// 10 pt).
  static func tiltTransform(tilt: CGPoint, lift: CGFloat) -> CATransform3D {
    var perspective = CATransform3DIdentity
    // `rotation3DEffect(perspective: 0.45)`: the vanishing point 0.45 of the card's longer side's reciprocal.
    perspective.m34 = -0.45 / max(size.width, size.height)
    func flat(_ t: CATransform3D) -> CATransform3D {
      var f = t
      // A flat picture: z in is 0 and z out is dropped (x, y and w are the 3 × 3 projection's).
      f.m13 = 0; f.m23 = 0; f.m43 = 0
      f.m31 = 0; f.m32 = 0; f.m33 = 1; f.m34 = 0
      return f
    }
    let aboutY = flat(CATransform3DConcat(CATransform3DMakeRotation(CGFloat(-tilt.x * maxTilt) * .pi / 180, 0, 1, 0), perspective))
    // y runs down here: a pointer at the bottom brings the bottom edge forward.
    let aboutX = flat(CATransform3DConcat(CATransform3DMakeRotation(CGFloat(tilt.y * maxTilt) * .pi / 180, 1, 0, 0), perspective))
    let scale = CATransform3DMakeScale(1 + 0.025 * lift, 1 + 0.025 * lift, 1)
    // Row vectors: the scale first, then the turn about y, then about x.
    return CATransform3DConcat(CATransform3DConcat(scale, aboutY), aboutX)
  }

  /// Room round the card's picture for its contact shadow and hairline.
  static let pictureMargin: CGFloat = 8
  /// The ink of the name and the Dew mark: light (the setup's ink) and dark.
  static func ink(dark: Bool) -> NSColor {
    dark ? NSColor(srgbRed: 244 / 255, green: 242 / 255, blue: 239 / 255, alpha: 1) : BrandColor.zero.nsColor(dark: true)
  }

  static func sinceText(_ date: Date) -> String { date.formatted(.dateTime.month(.abbreviated).year()).uppercased() }

  /// The card's outline: a rectangle with each corner scooped inward by a quarter circle of radius `notch` (y down), its
  /// arcs in 16 steps (`TicketShape`).
  static func ticketPath(_ rect: CGRect, notch: CGFloat = MemberCard.notch) -> CGPath {
    let r = min(notch, rect.width / 2, rect.height / 2)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
    p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
    arc(p, CGPoint(x: rect.maxX, y: rect.minY), r, 180, 90)
    p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
    arc(p, CGPoint(x: rect.maxX, y: rect.maxY), r, 270, 180)
    p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
    arc(p, CGPoint(x: rect.minX, y: rect.maxY), r, 360, 270)
    p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
    arc(p, CGPoint(x: rect.minX, y: rect.minY), r, 90, 0)
    p.closeSubpath()
    return p
  }

  private static func arc(_ p: CGMutablePath, _ center: CGPoint, _ r: CGFloat, _ from: Double, _ to: Double) {
    for i in 0...16 {
      let a = (from + (to - from) * Double(i) / 16) * .pi / 180
      p.addLine(to: CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a)))
    }
  }

  /// `TicketLightPath`: from the bottom-right notch, up the right side, round the top-right notch, along the top, into
  /// the top-left notch.
  private static func lightPath(_ rect: CGRect, inset: CGFloat) -> CGPath {
    let r = min(notch, rect.width / 2, rect.height / 2) + inset
    let br = CGPoint(x: rect.maxX, y: rect.maxY), tr = CGPoint(x: rect.maxX, y: rect.minY), tl = CGPoint(x: rect.minX, y: rect.minY)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: br.x - r * 0.7071, y: br.y - r * 0.7071))
    arc(p, br, r, 225, 270)
    p.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY + r))
    arc(p, tr, r, 90, 180)
    p.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY + inset))
    arc(p, tl, r, 0, 45)
    return p
  }

  // MARK: The window

  /// The window: at (20, 20), 216 × 194 pt, the same on every card: its size never changes.
  static let window = CGRect(x: 20, y: 20, width: 216, height: 194)
  /// The mascot's square in the window: 0.88 of its height, centered 6 pt to the right and sitting 6 pt into its bottom
  /// edge, so its feet are cut by the window as if standing behind its sill.
  static let mascotSide = (window.height * 0.88).rounded()
  /// How far the pet-name sticker's top sits above the window's bottom edge: it straddles the edge.
  static let stickerRise: CGFloat = 20

  /// The mascot's square in the card (`MemberWindowView`'s padding).
  static var mascotRect: CGRect {
    CGRect(x: window.minX + (window.width - mascotSide) / 2 + 6, y: window.minY + window.height - mascotSide + 6,
           width: mascotSide, height: mascotSide)
  }

  /// `MemberWindowShape` in `rect`: the ticket (notched corners, 16 pt) or the arch, a half circle across the top built
  /// from 8 pt steps like 8-bit art, then straight sides down to a flat bottom.
  static func windowPath(_ shape: MemberWindow, in rect: CGRect) -> CGPath {
    switch shape {
    case .ticket: return ticketPath(rect, notch: 16)
    case .arch: return archPath(rect, step: 8)
    }
  }

  /// `MemberWindowShape.arch`: each 8 pt row of the half circle is as wide as the circle at the row's lower edge, rounded
  /// out to whole steps.
  static func archPath(_ rect: CGRect, step: CGFloat) -> CGPath {
    let radius = rect.width / 2
    var rows: [(inset: CGFloat, top: CGFloat, bottom: CGFloat)] = []
    var top: CGFloat = 0
    while top < radius {
      let bottom = min(radius, top + step)
      let half = min(radius, (max(0, radius * radius - (radius - bottom) * (radius - bottom)).squareRoot() / step).rounded(.up) * step)
      rows.append((radius - half, top, bottom))
      top += step
    }
    var points = [CGPoint(x: 0, y: rect.height), CGPoint(x: 0, y: radius)]
    for row in rows.reversed() { points += [CGPoint(x: row.inset, y: row.bottom), CGPoint(x: row.inset, y: row.top)] }
    for row in rows { points += [CGPoint(x: rect.width - row.inset, y: row.top), CGPoint(x: rect.width - row.inset, y: row.bottom)] }
    points += [CGPoint(x: rect.width, y: radius), CGPoint(x: rect.width, y: rect.height)]
    let path = CGMutablePath()
    path.addLines(between: points.map { CGPoint(x: rect.minX + $0.x, y: rect.minY + $0.y) })
    path.closeSubpath()
    return path
  }

  /// `MemberWindowView` at `frame`: the look's landscape (pixel art on a 2 pt grid, no smoothing), its mascot standing
  /// in it (its vector art drawn at the square's size), cut to the look's shape; in dark a 1 pt white 14 % rim inside
  /// the edge (a 2 pt stroke, half of it cut away by the shape).
  static func drawWindow(_ cg: CGContext, _ look: MemberLook, dark: Bool, frame: CGRect) {
    let shape = windowPath(look.window, in: frame)
    cg.saveGState()
    cg.addPath(shape)
    cg.clip()
    cg.interpolationQuality = .none
    let none = [NSImageRep.HintKey.interpolation: NSNumber(value: NSImageInterpolation.none.rawValue)]
    DewImage.nsImage(named: look.landscape.assetName)?
      .draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: none)
    let mascot = mascotRect.offsetBy(dx: frame.minX - window.minX, dy: frame.minY - window.minY)
    DewImage.nsImage(named: MemberMascot.assetName(look.mascot))?
      .draw(in: mascot, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: none)
    if dark {
      cg.addPath(shape)
      cg.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
      cg.setLineWidth(2)
      cg.strokePath()
    }
    cg.restoreGState()
  }

  // MARK: The name

  static let nameSize: CGFloat = 42
  static let nameTracking: CGFloat = -0.8

  /// The name's face at `size`: display type, heavy.
  private static func nameFont(_ size: CGFloat) -> NSFont {
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    DewFont.display(size, weight: .heavy)
  }

  /// A line of display Heavy at `size`: ascender to descender and its leading.
  private static func lineHeight(_ size: CGFloat) -> CGFloat {
    let font = nameFont(size)
    return font.ascender - font.descender + font.leading
  }

  /// The name's lines and its one size (`MemberCard.nameLayout`): whole on one line at 42 pt when it fits the window's
  /// width, else broken at the space that keeps the longer line shortest. Both lines take one size, shrunk only as far
  /// as the longer one needs (never under 0.6x). One long word breaks at a ".", "_" or "-" that fits at the floor size,
  /// else anywhere. A longer line still too wide at 0.6x is cut off with "…": no third line.
  static func nameLayout(_ name: String) -> (lines: [String], size: CGFloat) {
    let font = nameFont(nameSize)
    func width(_ text: String) -> CGFloat {
      (text as NSString).size(withAttributes: [.font: font, .kern: nameTracking]).width
    }
    func fit(_ widest: CGFloat) -> CGFloat {
      max((nameSize * 0.6).rounded(), min(nameSize, (nameSize * window.width / max(widest, 1)).rounded(.down)))
    }
    if width(name) <= window.width { return ([name], nameSize) }
    let words = name.split(separator: " ").map(String.init)
    let widest = { (lines: [String]) in lines.map(width).max() ?? 0 }
    var splits = (1..<max(words.count, 1)).map { [words[..<$0].joined(separator: " "), words[$0...].joined(separator: " ")] }
    if words.count == 1 {
      // One word (an email's name part): whole while it fits at the floor size, else two lines at the ".", "_" or "-"
      // that keeps the longer line shortest, or anywhere when no such break fits at the floor.
      if width(name) * 0.6 <= window.width { return ([name], fit(width(name))) }
      let characters = Array(name)
      let cut = { (at: Int) in [String(characters[..<at]), String(characters[at...])] }
      let marks = characters.indices.dropLast().filter { ".-_".contains(characters[$0]) }.map { cut($0 + 1) }
      let fitting = marks.filter { widest($0) * 0.6 <= window.width }
      splits = fitting.isEmpty ? (1..<characters.count).map(cut) : fitting
    }
    let best = splits.min { widest($0) < widest($1) } ?? [name]
    return (best, fit(widest(best)))
  }

  /// One line of the name at 42 pt, display Heavy's own (ascender to descender, about 48 pt), whole points.
  private static let nameLine: CGFloat = ceil(lineHeight(nameSize))

  /// The gap between the name's two lines: baselines 1.05x the size apart, tight as a heavy display face wants.
  static func nameLineGap(_ size: CGFloat) -> CGFloat { (1.05 * size - nameLine * size / nameSize).rounded() }

  /// The name's top: its first line centered on the mock's 40 pt line from y 242, as CSS lays a line out; a one-line
  /// name drops by half a second line, so it sits as far from the window above as from the stamp below.
  static func nameTop(_ layout: (lines: [String], size: CGFloat)) -> CGFloat {
    242 + (40 - nameLine) / 2 + (layout.lines.count == 1 ? (1.05 * layout.size / 2).rounded() : 0)
  }

  /// Each line's box in the card (the VStack's rows, the window's width), its lines `nameLineGap` apart.
  static func nameLines(_ name: String) -> (lines: [(text: String, rect: CGRect)], size: CGFloat) {
    let layout = nameLayout(name)
    let line = lineHeight(layout.size), gap = nameLineGap(layout.size)
    var y = nameTop(layout)
    var out: [(text: String, rect: CGRect)] = []
    for text in layout.lines {
      out.append((text, CGRect(x: window.minX, y: y, width: window.width, height: line)))
      y += line + gap
    }
    return (out, layout.size)
  }

  /// The name's lines, each `Text` with `.lineLimit(1).minimumScaleFactor(0.9)`: shrunk to fit the window's width (to
  /// 90 % at most), then cut off with "…".
  private static func drawName(_ name: String, dark: Bool) {
    let layout = nameLines(name)
    for (text, rect) in layout.lines {
      let width = (text as NSString).size(withAttributes: [.font: nameFont(layout.size), .kern: nameTracking]).width
      let factor = width > rect.width ? max(0.9, rect.width / width) : 1
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineBreakMode = .byTruncatingTail
      let drawn = NSAttributedString(string: text, attributes: [.font: nameFont(layout.size * factor), .kern: nameTracking * factor,
                                                                .foregroundColor: ink(dark: dark), .paragraphStyle: paragraph])
      let height = rect.height * factor
      drawn.draw(with: CGRect(x: rect.minX, y: rect.minY + (rect.height - height) / 2, width: rect.width, height: height),
                 options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
    }
  }

  // MARK: The pet-name sticker (`MemberPetBox`, `PixelWord`)

  private static let petInk = NSColor(srgbRed: 0x15 / 255, green: 0x17 / 255, blue: 0x1E / 255, alpha: 1)
  private static let petSize: CGFloat = 9

  private static func pixelFont() -> NSFont {
    _ = DewFont.registerBundledFonts()
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    return NSFont(name: DewFont.pixelPostScriptName, size: petSize) ?? .monospacedSystemFont(ofSize: petSize, weight: .regular)
  }

  /// `PixelWord.letters`: each letter's ink, where it starts in its cell and how wide it is (a cell's 6 pixels when the
  /// font can't say), so letters sit one art pixel plus 0.5 pt apart by their own ink.
  static func petLetters(_ text: String) -> [(character: Character, inkX: CGFloat, inkWidth: CGFloat)] {
    let size = petSize, font = pixelFont()
    return text.map { character in
      var units = Array(String(character).utf16), glyphs = [CGGlyph](repeating: 0, count: units.count)
      guard units.count == 1, CTFontGetGlyphsForCharacters(font, &units, &glyphs, 1) else {
        return (character, size / 8, size * 6 / 8)
      }
      var rect = CGRect.zero
      CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &rect, 1)
      return rect.width > 0 ? (character, rect.minX, rect.width) : (character, 0, size * 3 / 8)
    }
  }

  private static var petSpacing: CGFloat { petSize / 8 + 0.5 }

  /// The box: the word, 12 pt high, 7 × 9 pt in, then 2 more.
  static func petBoxSize(_ key: String) -> CGSize {
    let letters = petLetters(MemberMascot.name(key).uppercased())
    let word = letters.reduce(0) { $0 + $1.inkWidth } + petSpacing * CGFloat(max(0, letters.count - 1))
    return CGSize(width: word + 18 + 4, height: 12 + 14 + 4)
  }

  /// The sticker's box where it's stuck: 12 pt from the card's left, its top `stickerRise` above the window's bottom
  /// (before its turn).
  static func stickerRect(_ key: String, window: CGRect = MemberCard.window, cardLeft: CGFloat = 0) -> CGRect {
    CGRect(origin: CGPoint(x: cardLeft + 12, y: window.maxY - stickerRise), size: petBoxSize(key))
  }

  /// The pet name stuck on askew (−8°, about its middle), with a hard printed edge in its own ink straight under it
  /// (`.shadow(color: ink, radius: 0, y: 1.5)`, turned with it); the box (`MemberPetBox`): dark ink on white (r4),
  /// inside a 2 pt dark border with a 1 pt dark line 4 pt in (r1), continuous corners, each `strokeBorder` inset by
  /// half its width.
  static func drawSticker(_ cg: CGContext, _ key: String, in frame: CGRect) {
    cg.saveGState()
    cg.translateBy(x: frame.midX, y: frame.midY)
    cg.rotate(by: -8 * .pi / 180)
    let rect = CGRect(x: -frame.width / 2, y: -frame.height / 2, width: frame.width, height: frame.height)
    cg.addPath(Shapes.continuous(rect.offsetBy(dx: 0, dy: 1.5), radius: 4))
    cg.setFillColor(petInk.cgColor)
    cg.fillPath()
    cg.addPath(Shapes.continuous(rect, radius: 4))
    cg.setFillColor(NSColor.white.cgColor)
    cg.fillPath()
    cg.addPath(Shapes.continuous(rect.insetBy(dx: 1, dy: 1), radius: 3))
    cg.setStrokeColor(petInk.cgColor)
    cg.setLineWidth(2)
    cg.strokePath()
    cg.addPath(Shapes.continuous(rect.insetBy(dx: 4.5, dy: 4.5), radius: 0.5))
    cg.setLineWidth(1)
    cg.strokePath()
    // `PixelWord`: each letter in a frame its ink's width, drawn from its ink's start, the row centered in its 12 pt line.
    let font = pixelFont()
    var x = rect.minX + 2 + 9
    for letter in petLetters(MemberMascot.name(key).uppercased()) {
      let text = NSAttributedString(string: String(letter.character), attributes: [.font: font, .foregroundColor: petInk])
      let height = text.size().height
      text.draw(at: CGPoint(x: x - letter.inkX, y: rect.minY + 2 + 7 + (12 - height) / 2))
      x += letter.inkWidth + petSpacing
    }
    cg.restoreGState()
  }

  /// Where the name, the mascot, the landscape and the window go in the card, for the E2E probes.
  static func parts(_ content: MemberCardView.Content) -> (name: CGRect, mascot: CGRect, window: CGRect) {
    let lines = nameLines(content.name).lines
    let name = lines.reduce(CGRect.null) { $0.union($1.rect) }
    return (name, mascotRect.intersection(window), window)
  }

  // MARK: The picture

  /// The card drawn at `scale`, `pictureMargin` round it (its contact shadow, the hairline). `still`: a picture of it to
  /// share or save (flat, a solid fill without grain, no contact shadow).
  static func picture(_ content: MemberCardView.Content, dark: Bool, still: Bool, reduceTransparency: Bool, scale: CGFloat,
                      logo: CGImage?, margin: CGFloat = MemberCard.pictureMargin) -> CGImage? {
    let size = CGSize(width: MemberCard.size.width + 2 * margin, height: MemberCard.size.height + 2 * margin)
    let w = Int(ceil(size.width * scale)), h = Int(ceil(size.height * scale))
    guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // y down, in points, the card at (margin, margin).
    cg.translateBy(x: 0, y: CGFloat(h))
    cg.scaleBy(x: scale, y: -scale)
    cg.translateBy(x: margin, y: margin)
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    let card = CGRect(origin: .zero, size: MemberCard.size)
    let shape = ticketPath(card)
    let ns = NSGraphicsContext(cgContext: cg, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ns
    appearance.performAsCurrentDrawingAppearance {
      // The emboss's contact shadow, outside the ticket only (none on a picture of it).
      if !still {
        cg.saveGState()
        let outside = CGMutablePath()
        outside.addRect(card.insetBy(dx: -margin, dy: -margin))
        outside.addPath(shape)
        cg.addPath(outside)
        cg.clip(using: .evenOdd)
        // Shadows are in pixels, y up: `EmbossedEdges`' 0.75 right, 1.25 down, a 1.5 pt blur.
        cg.setShadow(offset: CGSize(width: 0.75 * scale, height: -1.25 * scale), blur: 3 * scale,
                     color: NSColor.black.withAlphaComponent(dark ? 0.45 : 0.115).cgColor)
        cg.addPath(shape)
        cg.setFillColor(NSColor.black.cgColor)
        cg.fillPath()
        cg.restoreGState()
      }
      cg.saveGState()
      cg.addPath(shape)
      cg.clip()
      // Translucent peach / carbon over the window's own glass, with a fine still grain; a flat, stronger tint with
      // Reduce Transparency; a picture of it fully solid.
      let tint = still ? 1 : reduceTransparency ? (dark ? 0.9 : 0.92) : (dark ? frostTint.dark : frostTint.light)
      cg.setFillColor(Swatch.peachCarbon.withAlphaComponent(tint).cgColor(in: appearance))
      cg.fill(card)
      if !still && !reduceTransparency { grain(cg, dark: dark) }
      // The window, then the name under it, then the pet name stuck on the window's corner.
      drawWindow(cg, content.look, dark: dark, frame: window)
      drawName(content.name, dark: dark)
      drawSticker(cg, content.look.mascot, in: stickerRect(content.look.mascot))
      if let since = content.memberSince { stamp(cg, since, dark: dark) }
      dewMark(cg, logo: logo, dark: dark, scale: scale)
      cg.restoreGState()
      // `TicketLight`: the emboss's thin light along the ticket.
      cg.saveGState()
      cg.addPath(lightPath(card, inset: 0.375))
      cg.setLineWidth(0.75)
      cg.setLineCap(.round)
      cg.replacePathWithStrokedPath()
      cg.clip()
      if let gradient = lightGradient(card.size, peak: dark ? 0.2 : 0.55) {
        cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: card.width, y: card.height), options: [])
      }
      cg.restoreGState()
      // In light, a hairline so the pale peach stands apart from the pale glass.
      if !dark {
        cg.addPath(shape)
        cg.setStrokeColor(NSColor.black.withAlphaComponent(0.08).cgColor)
        cg.setLineWidth(0.5)
        cg.strokePath()
      }
    }
    NSGraphicsContext.restoreGraphicsState()
    return cg.makeImage()
  }

  /// `EmbossedEdges.lightStops`: white, fading in over the top's first 8.7 pt, brightest from the top-right corner, 85 %
  /// of it 61 % of the way down the right side, a quarter at the bottom-right corner.
  private static func lightGradient(_ size: CGSize, peak: Double) -> CGGradient? {
    let w = size.width, h = size.height, d = w * w + h * h
    func onTop(_ x: CGFloat) -> CGFloat { x * w / d }
    func onRight(_ y: CGFloat) -> CGFloat { (w * w + y * h) / d }
    let places: [CGFloat] = [0, onTop(8.7), onRight(0.9), onRight(0.61 * h), 1]
    let alphas: [CGFloat] = [0, peak * 0.85, peak, peak * 0.85, peak * 0.25]
    let colors = alphas.map { NSColor.white.withAlphaComponent($0).cgColor } as CFArray
    return CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: places)
  }

  /// `FrostGrain`: sparse 1 pt specks, light and dark, at a few per cent, from a fixed seed.
  private static let specks: (light: [CGPoint], dark: [CGPoint]) = {
    var seed: UInt64 = 0x6D65_6D62_6572_2D63 // "member-c"
    func next() -> UInt64 {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return seed >> 33
    }
    let count = Int(size.width * size.height / 36)
    var light: [CGPoint] = [], darkSpecks: [CGPoint] = []
    for i in 0..<count {
      let p = CGPoint(x: CGFloat(next() % UInt64(size.width)), y: CGFloat(next() % UInt64(size.height)))
      if i.isMultiple(of: 2) { light.append(p) } else { darkSpecks.append(p) }
    }
    return (light, darkSpecks)
  }()

  private static func grain(_ cg: CGContext, dark: Bool) {
    cg.setFillColor(NSColor.white.withAlphaComponent(dark ? 0.04 : 0.05).cgColor)
    cg.fill(specks.light.map { CGRect(origin: $0, size: CGSize(width: 1, height: 1)) })
    cg.setFillColor(NSColor.black.withAlphaComponent(dark ? 0.05 : 0.03).cgColor)
    cg.fill(specks.dark.map { CGRect(origin: $0, size: CGSize(width: 1, height: 1)) })
  }

  /// `MemberStamp`: "MEMBER SINCE" (8.5 pt bold, 1.4 tracking; in light a deeper orange, #B5560C, about 3.5:1 on peach)
  /// over the month and year (display Bold 17, 0.6), 2 pt apart, 10 × 7 / 6 pt in, a 2 pt border (r7) and a 0.75 pt ring
  /// 2.75 pt outside it (r9.5), in mandarin ink (full in dark, 88 % in light), turned −7°; 23.5 pt in from the left
  /// (the turned ring then starts on the window's and the name's left edge) and 22 up from the bottom. The corners are
  /// continuous.
  private static func stamp(_ cg: CGContext, _ date: Date, dark: Bool) {
    let ink = BrandColor.mandarin.nsColor(dark: dark)  // the brand's mandarin in both appearances (`MemberCard`)
    let labelInk = dark ? ink : NSColor(srgbRed: 0xB5 / 255, green: 0x56 / 255, blue: 0x0C / 255, alpha: 1)
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    let caption = NSAttributedString(string: "MEMBER SINCE", attributes: [.font: NSFont.systemFont(ofSize: 8.5, weight: .bold), .kern: 1.4, .foregroundColor: labelInk])
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    let dateFont = DewFont.display(17, weight: .bold)
    let value = NSAttributedString(string: sinceText(date), attributes: [.font: dateFont, .kern: 0.6, .foregroundColor: ink])
    let cs = caption.size(), vs = value.size()
    let box = CGSize(width: ceil(max(cs.width, vs.width)) + 20, height: ceil(cs.height + 2 + vs.height) + 13)
    let frame = CGRect(x: 23.5, y: MemberCard.size.height - 22 - box.height, width: box.width, height: box.height)
    cg.saveGState()
    cg.setAlpha(dark ? 1 : 0.88)
    cg.beginTransparencyLayer(auxiliaryInfo: nil)
    cg.translateBy(x: frame.midX, y: frame.midY)
    cg.rotate(by: -7 * .pi / 180)
    let local = CGRect(x: -box.width / 2, y: -box.height / 2, width: box.width, height: box.height)
    cg.setStrokeColor(ink.cgColor)
    cg.setLineWidth(2)
    cg.addPath(Shapes.continuous(local.insetBy(dx: 1, dy: 1), radius: 6))
    cg.strokePath()
    cg.setLineWidth(0.75)
    let ring = local.insetBy(dx: -2.75 + 0.375, dy: -2.75 + 0.375)
    cg.addPath(Shapes.continuous(ring, radius: 9.5 - 0.375))
    cg.strokePath()
    caption.draw(at: CGPoint(x: local.minX + 10, y: local.minY + 7))
    value.draw(at: CGPoint(x: local.minX + 10, y: local.minY + 7 + cs.height + 2))
    cg.endTransparencyLayer()
    cg.restoreGState()
  }

  /// The app icon (24 pt; in light, a black 14 % shadow, r1, 0.5 down) and "Dew" (display Bold 15), 6 pt apart, 20 pt in
  /// from the right and 30 up from the bottom.
  private static func dewMark(_ cg: CGContext, logo: CGImage?, dark: Bool, scale: CGFloat) {
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    let font = DewFont.display(15, weight: .bold)
    let word = NSAttributedString(string: "Dew", attributes: [.font: font, .foregroundColor: ink(dark: dark)])
    let ws = word.size()
    let height = max(24, ws.height)
    let right = MemberCard.size.width - 20, bottom = MemberCard.size.height - 30
    let wordX = right - ws.width
    word.draw(at: CGPoint(x: wordX, y: bottom - height + (height - ws.height) / 2))
    guard let logo else { return }
    let rect = CGRect(x: wordX - 6 - 24, y: bottom - height + (height - 24) / 2, width: 24, height: 24)
    cg.saveGState()
    if !dark { cg.setShadow(offset: CGSize(width: 0, height: -0.5 * scale), blur: 2 * scale, color: NSColor.black.withAlphaComponent(0.14).cgColor) }
    cg.interpolationQuality = .high
    cg.translateBy(x: rect.minX, y: rect.maxY)
    cg.scaleBy(x: 1, y: -1)
    cg.draw(logo, in: CGRect(origin: .zero, size: rect.size))
    cg.restoreGState()
  }

  /// The card as a PNG for sharing or saving: a still picture at 2x (512 × 848 px), its notches transparent, 144 dpi so
  /// it shows at the card's own 256 × 424 pt.
  static func png(_ content: MemberCardView.Content, dark: Bool, logo: CGImage?) -> Data? {
    guard let image = picture(content, dark: dark, still: true, reduceTransparency: false, scale: 2, logo: logo, margin: 0) else { return nil }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = size
    return rep.representation(using: .png, properties: [:])
  }
}

#if DEBUG && DEW_E2E
/// Snapshots: all 162 member-card mascots (`MemberMascot.all`, numbered in order) in their windows with their pet-name
/// stickers, as the card draws them, one sheet per window shape (`mascots-<arch|ticket>-<light|dark>.png`). Mascot i
/// stands in its kind's landscape pool[i % pool.count]. Twelve across in 134 pt columns 10 apart, rows 12 apart, each
/// window (and its sticker) at 0.6 in a 130 × 131 box over "<n>. <pet name>" (10 pt medium, one line, centered), 16 pt
/// in, on the card's tint; at 2x.
@MainActor
enum MascotSheet {
  static func write(dark: Bool) {
    for window in MemberWindow.allCases { write(dark: dark, window: window) }
  }

  private static func write(dark: Bool, window shape: MemberWindow) {
    // text-size: artwork (the member card, also exported as a PNG, keeps its sizes everywhere)
    let columns = 12, label = NSFont.systemFont(ofSize: 10, weight: .medium)
    let labelHeight = ceil(label.ascender - label.descender + label.leading)
    let cell = CGSize(width: 134, height: 131 + 2 + labelHeight)
    let rows = (MemberMascot.all.count + columns - 1) / columns
    let size = CGSize(width: 16 * 2 + CGFloat(columns) * cell.width + CGFloat(columns - 1) * 10,
                      height: 16 * 2 + CGFloat(rows) * cell.height + CGFloat(rows - 1) * 12)
    let scale: CGFloat = 2
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    guard let cg = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    cg.translateBy(x: 0, y: size.height * scale)
    cg.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
    appearance.performAsCurrentDrawingAppearance {
      cg.setFillColor((dark ? NSColor.black : NSColor.white).cgColor)
      cg.fill(CGRect(origin: .zero, size: size))
      cg.setFillColor(Swatch.peachCarbon.withAlphaComponent(dark ? 0.9 : 1).cgColor(in: appearance))
      cg.fill(CGRect(origin: .zero, size: size))
      let ink = dark ? NSColor.white.withAlphaComponent(0.85) : NSColor.black.withAlphaComponent(0.75)
      let paragraph = NSMutableParagraphStyle()
      paragraph.alignment = .center
      paragraph.lineBreakMode = .byTruncatingTail
      for (index, mascot) in MemberMascot.all.enumerated() {
        let x = 16 + CGFloat(index % columns) * (cell.width + 10), y = 16 + CGFloat(index / columns) * (cell.height + 12)
        let pool = MemberLandscape.pool(space: MemberMascot.isSpace(mascot.key))
        let look = MemberLook(mascot: mascot.key, landscape: pool[index % pool.count], window: shape)
        // `MemberWindowSample` at 0.6 from its top-left: the window, and its sticker as on the card.
        cg.saveGState()
        cg.translateBy(x: x, y: y)
        cg.scaleBy(x: 0.6, y: 0.6)
        let frame = CGRect(origin: .zero, size: MemberCard.window.size)
        MemberCard.drawWindow(cg, look, dark: dark, frame: frame)
        MemberCard.drawSticker(cg, mascot.key, in: MemberCard.stickerRect(mascot.key, window: frame, cardLeft: -MemberCard.window.minX))
        cg.restoreGState()
        NSAttributedString(string: "\(index + 1). \(mascot.name)", attributes: [.font: label, .foregroundColor: ink, .paragraphStyle: paragraph])
          .draw(with: CGRect(x: x, y: y + 131 + 2, width: cell.width, height: labelHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
      }
    }
    NSGraphicsContext.restoreGraphicsState()
    guard let image = cg.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
    guard let folder = Harness.hooks?.snapshotDirectory else { return }
    try? data.write(to: folder.appendingPathComponent("mascots-\(shape.rawValue)-\(dark ? "dark" : "light").png"))
  }
}
#endif
