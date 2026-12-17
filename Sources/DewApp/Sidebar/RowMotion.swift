import AppKit
import DewCore

// The sidebar rows' small motions, in Core Animation: the icon slot's card flip (`simplePivotY`), the lock's flip
// (`PinToggle`), a closed folder's or divider's drop-in (the icon's anchor, its bounce and the row's glow) and its
// count's roll (`FolderCountLabel`, `.numericText`).

/// `simplePivotY`: a face turns away about its vertical middle (0.1 s ease-out to 89.99°), then the next one turns in
/// from the other side (0.1 s ease-in, after 0.1 s), seen at perspective 0.5. Reversed, both turn the other way. Both
/// halves and the wait between them at the app's length (`Motion.scaled`).
@MainActor
enum PivotY {
  /// Each half as designed (the motions take it through `Motion.scaled`, the wait between them through `Motion.duration`).
  static let time = 0.1
  static let angle = 89.99 * Double.pi / 180
  private static let key = "dew.pivotY"
  /// Marks `comeIn`'s animation, which `goOut` reverses when it cuts it short.
  private static let incoming = "dew.pivotY.in"

  /// The layer's own transform, then turned by `angle` about its middle, at `rotation3DEffect`'s perspective 0.5.
  static func turned(_ layer: CALayer, by angle: Double) -> CATransform3D {
    let size = layer.bounds.size
    let c = CGPoint(x: (0.5 - layer.anchorPoint.x) * size.width, y: (0.5 - layer.anchorPoint.y) * size.height)
    var perspective = CATransform3DIdentity
    perspective.m34 = -0.5 / max(1, max(size.width, size.height))
    var m = CATransform3DMakeTranslation(-c.x, -c.y, 0)
    m = CATransform3DConcat(m, CATransform3DMakeRotation(angle, 0, 1, 0))
    m = CATransform3DConcat(m, perspective)
    m = CATransform3DConcat(m, CATransform3DMakeTranslation(c.x, c.y, 0))
    return CATransform3DConcat(layer.transform, m)
  }

  /// The insertion: from edge-on to flat, after the face before has turned away.
  static func comeIn(_ layer: CALayer, reversed: Bool) {
    let motion = Motion.scaled(Animation.easeIn(duration: time).delay(time)).caAnimation(keyPath: "transform", in: layer)
    guard let basic = motion as? CABasicAnimation else { return }
    basic.fromValue = NSValue(caTransform3D: turned(layer, by: reversed ? angle : -angle))
    basic.toValue = NSValue(caTransform3D: layer.transform)
    basic.setValue(true, forKey: incoming)
    layer.add(basic, forKey: key)
  }

  /// The removal: from flat to edge-on, held there until `stop` (the row hides the face then). A face still turning in
  /// (a hover that left at once) turns back the way it came, from where it's drawn: from flat it flashed whole while
  /// still edge-on, and turned on through flat it flashed whole on the way.
  static func goOut(_ layer: CALayer, reversed: Bool) {
    let motion = Motion.scaled(Animation.easeOut(duration: time)).caAnimation(keyPath: "transform", in: layer)
    guard let basic = motion as? CABasicAnimation else { return }
    let turningIn = (layer.animation(forKey: key) as? CABasicAnimation).flatMap { $0.value(forKey: incoming) != nil ? $0 : nil }
    basic.fromValue = turningIn.flatMap { _ in layer.presentation()?.transform }.map { NSValue(caTransform3D: $0) }
      ?? NSValue(caTransform3D: layer.transform)
    basic.toValue = turningIn?.fromValue ?? NSValue(caTransform3D: turned(layer, by: reversed ? -angle : angle))
    basic.fillMode = .forwards
    basic.isRemovedOnCompletion = false
    layer.add(basic, forKey: key)
  }

  static func stop(_ layer: CALayer) { layer.removeAnimation(forKey: key) }
}

/// The pin on a page's row (TabRow.swift's `PinToggle` in `tabActionStyle(.icon)`): the filled pin over its outline,
/// cross-fading (the fill 100 % pinned, 60 % pinned and hovered, 40 % hovered unpinned, none at rest unpinned). The pin is
/// Dew's diagonal one (`DewSymbol.pin`), so it doesn't turn: pinning only fills it, and the press is the button's own
/// (design rule M2). A change of the pin eases in and out over 0.3 s, of the hover over 0.1 s on a pinned page, 0.3 s
/// on an unpinned one. Pinned pages were once called pinned, hence the names `PinToggle` and `pinned`.
@MainActor
final class PinToggle: TabActionButton {
  /// The page is pinned.
  var isOn = false { didSet { if isOn != oldValue { needsLayout = true } } }
  private let pinFaces = StillLayer()
  private let filled = StillLayer()
  private let outline = StillLayer()
  private var shown: (on: Bool, hovered: Bool)?

  init(drawOnly: Bool = false) {
    super.init(symbol: "dew.pin.fill", drawOnly: drawOnly)
    glyphLayer.isHidden = true
    for l in [filled, outline] { pinFaces.addSublayer(l) }
    pressLayer.addSublayer(pinFaces)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Its row shows another page: the next draw shows that page's face at once, with no crossfade from the last one's
  /// (a reused row turning an unpinned page's outline into a pinned page's filled pin), and a crossfade still running
  /// ends now.
  func forgetShown() {
    shown = nil
    for layer in [filled, outline, pinFaces] { layer.removeAllAnimations() }
    needsLayout = true
  }

  override func drawGlyph(lit hovered: Bool, appearance: NSAppearance, hoverMotion: Animation?) {
    let fill: CGFloat = isOn ? (hovered ? 0.6 : 1) : (hovered ? 0.4 : 0)
    var change: Animation?
    if let shown {
      if shown.on != isOn { change = .easeInOut(duration: 0.3) } else if shown.hovered != hovered { change = .easeInOut(duration: isOn ? 0.1 : 0.3) }
    }
    shown = (isOn, hovered)
    let motion = AnimationPolicy.app(change)
    let scale = window?.backingScaleFactor ?? 2
    let ink = NSColor.labelColor.opacity(0.6)
    let solid = SymbolImages.image("dew.pin.fill", pointSize: pointSize, weight: .bold, color: ink, appearance: appearance, scale: scale)
    let line = SymbolImages.image("dew.pin", pointSize: pointSize, weight: .bold, color: ink, appearance: appearance, scale: scale)
    pinFaces.bounds = CGRect(origin: .zero, size: bounds.size)
    pinFaces.position = CGPoint(x: bounds.midX, y: bounds.midY)
    for (layer, image) in [(filled, solid), (outline, line)] {
      guard let image else { continue }
      layer.contents = image.image
      layer.contentsScale = image.scale
      layer.bounds = CGRect(origin: .zero, size: image.size)
      layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }
    LayerMotion.set(filled, "opacity", to: fill, animation: motion)
    LayerMotion.set(outline, "opacity", to: 1 - fill, animation: motion)
    LayerMotion.set(pinFaces, "opacity", to: hovered ? 1 : 0.85, animation: hoverMotion)
  }
}

/// A closed folder's or divider's drop-in (FolderDropIn.swift): its icon's place for the preview to go into
/// (`FolderIconAnchors`), and as a page lands, the icon's one small bounce (1 → 1.22 → 0.94 → 1 over 0.11, 0.11 and
/// 0.10 s) and the row's one soft accent glow (in over 0.13 s, out over 0.42 s: the accent at 20 % with a 5 pt shadow at
/// 35 %). A cell handed another row starts over, playing nothing.
@MainActor
final class DropIn {
  /// Under the icon, its size: where the preview goes.
  let anchor = FolderIconAnchorView()
  /// Behind the row's fill.
  let glow = StillShapeLayer()
  private var item: UUID?
  private var landings: Int?
  private var glowOff: DispatchWorkItem?

  init() {
    anchor.autoresizingMask = [.width, .height]
    glow.isHidden = true
    glow.shadowOffset = .zero
    glow.shadowRadius = 5
    // The shadow takes the fill's own 20 % too.
    glow.shadowOpacity = 0.35 * 0.2
  }

  /// The icon it marks (the anchor goes in it) and the layer the glow goes under.
  func install(icon: NSView, glowBelow layer: CALayer, in host: CALayer) {
    anchor.frame = icon.bounds
    icon.addSubview(anchor)
    host.insertSublayer(glow, below: layer)
  }

  /// The row shows `id`: its icon registers for it.
  func show(_ id: UUID) {
    guard id != item else { return }
    item = id
    landings = nil
    if let old = anchor.id { FolderIconAnchors.unregister(anchor, id: old) }
    anchor.id = id
    if anchor.window != nil { FolderIconAnchors.register(anchor, id: id) }
    glow.removeAllAnimations()
    glow.isHidden = true
  }

  /// The row's landings (`FolderDropIn.landings`): one more plays the bounce on `bounce` and the glow in `pill`.
  func update(landings count: Int, bounce: CALayer, pill: CGPath, in bounds: CGRect, color: NSColor, appearance: NSAppearance) {
    defer { landings = count }
    glow.frame = bounds
    glow.path = pill
    glow.shadowPath = pill
    glow.fillColor = color.opacity(0.2).cgColor(in: appearance)
    glow.shadowColor = color.cgColor(in: appearance)
    guard let last = landings, count > last else { return }
    FolderDropIn.mark("bounce")
    let scale = CAKeyframeAnimation(keyPath: "transform.scale")
    scale.values = [1, 1.22, 0.94, 1]
    scale.keyTimes = [0, NSNumber(value: 0.11 / 0.32), NSNumber(value: 0.22 / 0.32), 1]
    scale.calculationMode = .cubic
    scale.duration = Motion.duration(0.32)  // keyTimes are shares: the whole bounce at the app's length
    bounce.add(scale, forKey: "dew.dropInBounce")
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [0, 1, 0]
    fade.keyTimes = [0, NSNumber(value: 0.13 / 0.55), 1]
    fade.calculationMode = .cubic
    fade.duration = Motion.duration(0.55)
    glow.opacity = 0
    glow.isHidden = false
    glow.add(fade, forKey: "dew.dropInGlow")
    glowOff?.cancel()
    let off = DispatchWorkItem { [weak glow] in glow?.isHidden = true }
    glowOff = off
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: off)
  }
}

/// `FolderCountLabel`'s "· N pages" (or "· N"), its number rolling a step as it changes on the same row
/// (`.contentTransition(.numericText)` on `.snappy(duration: 0.25)`): the old number out upward and fading, the new one in
/// from below (the other way for fewer). Not with animations off or Reduce Motion.
@MainActor
final class CountRoll {
  private var shown: (item: UUID, count: Int)?
  private var roll: (from: Int, to: Int)?
  private var labels: [Label] = []
  private var end: DispatchWorkItem?
  /// `.snappy(duration: 0.25)` at the app's length (`Motion`); the roll's end waits for the same.
  private static var rollMotion: Animation { Motion.scaled(.snappy(duration: 0.25)) }
  /// Lays the row out again once a roll is over (its number back in its label).
  var finished: (() -> Void)?

  /// The count's text: "· " in primary at 45 % (35 % in light), the rest secondary; the number left clear while it rolls.
  func text(_ count: Int, words: Bool, size: CGFloat, dark: Bool) -> NSAttributedString {
    let font = DewType.font(size)
    let text = NSMutableAttributedString(string: "· ", attributes: [.font: font, .foregroundColor: NSColor.labelColor.opacity(dark ? 0.45 : 0.35)])
    text.append(NSAttributedString(string: "\(count)", attributes: [.font: font, .foregroundColor: roll == nil ? NSColor.secondaryLabelColor : .clear]))
    if words { text.append(NSAttributedString(string: " page\(count == 1 ? "" : "s")", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])) }
    return text
  }

  /// Before the text: a new count on the same row starts a roll.
  func begin(_ count: Int, item: UUID) {
    defer { shown = (item, count) }
    guard let shown, shown.item == item else { stop(); return }
    guard shown.count != count, AnimationPolicy.app.enabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    stop()
    roll = (shown.count, count)
  }

  /// After the label has its text and frame: the rolling numbers over its own (cleared) one.
  func place(on label: Label, size: CGFloat) {
    guard let roll else { return }
    let font = DewType.font(size)
    let x = 2 + ceil(("· " as NSString).size(withAttributes: [.font: font]).width)
    if labels.isEmpty {
      let up = roll.to > roll.from
      let reach = label.bounds.height * 0.6
      let flipped = label.isFlipped
      for (number, comingIn) in [(roll.from, false), (roll.to, true)] {
        let digits = Label(labelWithString: "\(number)")
        digits.font = font
        digits.textColor = .secondaryLabelColor
        digits.wantsLayer = true
        label.addSubview(digits)
        labels.append(digits)
        let s = digits.intrinsicContentSize
        digits.frame = CGRect(x: x - 2, y: (label.bounds.height - s.height) / 2, width: s.width, height: s.height)
        guard let layer = digits.layer else { continue }
        // The new one in from below (more) or above (fewer); the old one out the other way.
        let below = (up ? reach : -reach) * (flipped ? 1 : -1)
        let motion = Self.rollMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(comingIn ? below : 0, forKeyPath: "transform.translation.y")
        layer.opacity = comingIn ? 0 : 1
        CATransaction.commit()
        LayerMotion.replace(layer, "transform.translation.y", to: comingIn ? 0 : -below, animation: motion, gated: false)
        LayerMotion.set(layer, "opacity", to: comingIn ? 1 : 0, animation: motion, gated: false)
      }
      let work = DispatchWorkItem { [weak self] in
        self?.stop()
        self?.finished?()
      }
      end = work
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.rollMotion.duration, execute: work)
    } else {
      for digits in labels { digits.frame.origin.x = x - 2 }
    }
  }

  private func stop() {
    end?.cancel()
    end = nil
    labels.forEach { $0.removeFromSuperview() }
    labels = []
    roll = nil
  }
}

/// When a row's observations start: the page list hands a reused cell its new page inside NSTableView's own layout,
/// and an observation made there tracks its first reads inside AppKit's layout tracking, so the table would join the
/// row's read set and lay out again on the row's changes. The row reads what it shows at once (it
/// draws the new page in this frame, never the last one's), and makes its observations on the next turn, out of that
/// layout. Only the last request runs.
@MainActor
final class ObserveLater {
  private var token = 0

  /// Runs `start` on the next turn of the main queue, unless asked again or canceled first.
  func start(_ start: @escaping @MainActor () -> Void) {
    token &+= 1
    let mine = token
    DispatchQueue.main.async { [weak self] in
      guard let self, self.token == mine else { return }
      start()
    }
  }

  /// Runs `start` at the app's next update flush (`UpdateCycle`: this turn's, if it hasn't run yet), or on the next
  /// turn of the main queue if that comes first, once, unless asked again or canceled first. Both run outside AppKit's
  /// layout and display (the flush is ordered ahead of them), so the observations made there track only the row. For a
  /// row back in its window (`TabRow.resumeObserving`): a write made after it read what it shows and before
  /// this turn's flush is compared at that flush, as its observation would have taken it, not a turn late.
  func startSoon(_ start: @escaping @MainActor () -> Void) {
    token &+= 1
    let mine = token
    UpdateCycle.shared.enqueue { [weak self] in self?.run(mine, start) }
    DispatchQueue.main.async { [weak self] in self?.run(mine, start) }
  }

  private func run(_ mine: Int, _ start: @MainActor () -> Void) {
    guard token == mine else { return }
    token &+= 1
    start()
  }

  func cancel() { token &+= 1 }
}
