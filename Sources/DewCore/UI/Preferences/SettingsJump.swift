import AppKit
import QuartzCore

/// Settings' search, the jump: the row picked in the results is scrolled a third of the way down its page and marked
/// with the corner brackets Dew Agent's guide draws round a control, held 1 s, then faded over 1 s. In AppKit, on the row's
/// tagged view (`UIAnchors`).
@MainActor
public enum SettingsJump {
  /// How long the mark is held, then how long it fades (no fade with Animations off: it just goes).
  public static let hold: TimeInterval = 1
  public static let fade: TimeInterval = 1
  /// Where the row's top lands in the page's visible height.
  public static let scrollFraction: CGFloat = 1.0 / 3

  /// Runs `work` after `delay`: the main queue's clock, which a test replaces to drain the hold and fade without waiting.
  public static var after: (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Void = { delay, work in
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
  }

  /// The mark showing now, so a second jump replaces the first.
  private static weak var current: SettingsJumpMark?
  /// The jump whose row is still being looked for: a newer jump, or `clear`, ends an older one's look.
  private static var latest = 0

  /// A new jump's number, for `isLatest` while its tab lays out.
  public static func begin() -> Int {
    latest += 1
    return latest
  }

  /// No newer jump or `clear` since `jump` began.
  public static func isLatest(_ jump: Int) -> Bool { jump == latest }

  /// The row to light in `window` for a jump along `chain` (`SettingsSearch.landing`): the first one laid out and showing,
  /// the row itself or a switch that shows it. Nil while none is yet (the tab is still switching).
  public static func target(_ chain: [SettingsSearchEntry], in window: NSWindow) -> (anchor: String, view: NSView)? {
    for entry in chain {
      if let view = UIAnchors.taggedView(entry.anchor, in: window), !view.isHiddenOrHasHiddenAncestor, view.bounds.height > 0 {
        return (entry.anchor, view)
      }
    }
    return nil
  }

  /// Scrolls `view`'s page so its top sits `scrollFraction` down the visible part (no further than the page goes), then
  /// marks it. False when the view isn't in a scroll view or window.
  @discardableResult
  public static func reveal(_ view: NSView, color: NSColor, animated: Bool) -> Bool {
    guard view.window != nil else { return false }
    scroll(to: view)
    mark(view, color: color, animated: animated)
    return true
  }

  /// Scrolls `view`'s page so its top sits `scrollFraction` down the visible part (no further than the page goes), with
  /// no mark: for a guide box that's drawn on it instead (a Dew team reply's Show me).
  public static func scroll(to view: NSView) {
    if let scroll = view.enclosingScrollView, let document = scroll.documentView {
      let clip = scroll.contentView
      let inDocument = view.convert(view.bounds, to: document)
      let visible = clip.bounds.height
      // A flipped document counts down from its top; an unflipped one from its bottom.
      let topFromTop = document.isFlipped ? inDocument.minY : document.bounds.height - inDocument.maxY
      let wanted = max(0, min(topFromTop - visible * scrollFraction, document.bounds.height - visible))
      let y = document.isFlipped ? wanted : document.bounds.height - visible - wanted
      clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
      scroll.reflectScrolledClipView(clip)
    }
  }

  /// The brackets on `view`'s frame, in its scroll view's document (so they scroll with the row), or over the view.
  public static func mark(_ view: NSView, color: NSColor, animated: Bool) {
    current?.removeFromSuperview()
    let host = view.enclosingScrollView?.documentView ?? view.superview ?? view
    let frame = view.convert(view.bounds, to: host)
    let mark = SettingsJumpMark(frame: frame, color: color)
    host.addSubview(mark, positioned: .above, relativeTo: nil)
    current = mark
    mark.run(hold: hold, fade: animated ? fade : 0)
  }

  /// Ends a mark that's showing (the search started again, Settings closed).
  public static func clear() {
    latest += 1
    current?.removeFromSuperview()
    current = nil
  }

  /// The guide's brackets (`AgentCornerBrackets`, 2.5 pt, round caps, the stroke inside the rect): four corners whose
  /// arms are a quarter of the side, at least the corner and 4 pt, at most the corner and 12 pt or a third of the side.
  public static func bracketPath(in rect: CGRect, radius: CGFloat, inset: CGFloat = 1.25) -> CGPath {
    let box = rect.insetBy(dx: inset, dy: inset)
    let r = min(radius, box.width / 4, box.height / 4)
    let ax = AgentBrackets.arm(side: box.width, radius: r), ay = AgentBrackets.arm(side: box.height, radius: r)
    let (x0, y0, x1, y1) = (box.minX, box.minY, box.maxX, box.maxY)
    let p = CGMutablePath()
    func corner(_ from: CGPoint, _ start: CGPoint, _ tip: CGPoint, _ end: CGPoint, _ to: CGPoint) {
      p.move(to: from); p.addLine(to: start)
      p.addQuadCurve(to: end, control: tip); p.addLine(to: to)
    }
    corner(CGPoint(x: x0, y: y0 + ay), CGPoint(x: x0, y: y0 + r), CGPoint(x: x0, y: y0), CGPoint(x: x0 + r, y: y0), CGPoint(x: x0 + ax, y: y0))
    corner(CGPoint(x: x1 - ax, y: y0), CGPoint(x: x1 - r, y: y0), CGPoint(x: x1, y: y0), CGPoint(x: x1, y: y0 + r), CGPoint(x: x1, y: y0 + ay))
    corner(CGPoint(x: x1, y: y1 - ay), CGPoint(x: x1, y: y1 - r), CGPoint(x: x1, y: y1), CGPoint(x: x1 - r, y: y1), CGPoint(x: x1 - ax, y: y1))
    corner(CGPoint(x: x0 + ax, y: y1), CGPoint(x: x0 + r, y: y1), CGPoint(x: x0, y: y1), CGPoint(x: x0, y: y1 - r), CGPoint(x: x0, y: y1 - ay))
    return p
  }
}

/// The brackets over the jumped-to row: drawn by one shape layer, taking no clicks, with no glow (the rule that
/// raised marks never cast an all-round shadow).
final class SettingsJumpMark: NSView {
  private let shape = CAShapeLayer()
  private let fill = CAShapeLayer()

  init(frame: NSRect, color: NSColor) {
    super.init(frame: frame)
    wantsLayer = true
    identifier = NSUserInterfaceItemIdentifier("settings.search.mark")
    // A Settings card's corner (`SettingsMetrics.cardRadius`).
    let radius = min(10, frame.height / 2)
    let bounds = CGRect(origin: .zero, size: frame.size)
    fill.path = CGPath(roundedRect: bounds.insetBy(dx: 1.25, dy: 1.25), cornerWidth: radius, cornerHeight: radius, transform: nil)
    fill.fillColor = color.withAlphaComponent(0.06).cgColor
    shape.path = SettingsJump.bracketPath(in: bounds, radius: radius)
    shape.strokeColor = color.cgColor
    shape.fillColor = nil
    shape.lineWidth = 2.5
    shape.lineCap = .round
    shape.lineJoin = .round
    layer?.addSublayer(fill)
    layer?.addSublayer(shape)
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Held, then faded and removed. `fade` 0: removed at the end of the hold, with nothing animated.
  func run(hold: TimeInterval, fade: TimeInterval) {
    SettingsJump.after(hold) { [weak self] in
      guard let self, self.superview != nil else { return }
      guard fade > 0 else { self.removeFromSuperview(); return }
      NSAnimationContext.runAnimationGroup({ context in
        context.duration = Motion.duration(fade)
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        self.animator().alphaValue = 0
      }, completionHandler: { [weak self] in
        MainActor.assumeIsolated { self?.removeFromSuperview() }
      })
    }
  }
}
