import AppKit
import DewCore

/// What agents point out to the person on a page (Content/Feedback/AgentPointOverlay.swift's `AgentPointOverlay`, in
/// AppKit): a box round an element or area (corner brackets), with a tag, a note beside it, or a note with an arrow to
/// it; a sign at the view's edge for one scrolled out of it. Over the page view's frame, clipped to it, taking no clicks;
/// tags and notes keep off the agent's marker and a question's banner (`AgentPresence.keepClear`) and every box, in the
/// order of what they point at (`AgentPointingLayout.stack`). Each fades in on a 0.2 s ease-out; an arrow draws itself
/// in from its note (0.35 s ease-out), its head at the end. Whole and still with animations off or Reduce Motion.
@MainActor
final class AgentPointOverlay: NSView {
  private let app: AppState
  let tab: BrowserTab
  private var views: [String: AgentPointingView] = [:]
  private var observation: StateObservation?
  /// The page view's top left in the card, where Dew's own things over the page are measured (`keepClear`).
  var origin: CGPoint = .zero { didSet { if origin != oldValue { refresh() } } }

  /// What it draws, read in its observation and compared as a whole: `refresh` (from `origin` and `layout()`, in the root's
  /// and the card's layout passes) reads only this.
  struct Shown: Equatable {
    var entries: [AgentPresence.PointingBook.Entry] = []
    var keepClear: [String: CGRect] = [:]
    var look = MarkerLook()
  }

  private var shown = Shown()

  init(app: AppState, tab: BrowserTab) {
    self.app = app
    self.tab = tab
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    setAccessibilityElement(false)
    ViewAnchors.tag(self, "agent.point.\(tab.id.uuidString)")
    observation = StateObservation(value: { [weak self] in self?.read() ?? Shown() }, changed: { [weak self] _ in
      guard let self else { return }
      self.shown = self.read()
      self.refresh()
    })
    shown = read()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func removeFromSuperview() {
    observation?.cancel()
    super.removeFromSuperview()
  }

  /// The page's pointings (none while markers are hidden), where Dew's own things are over it, and the palette's look.
  private func read() -> Shown {
    let presence = AgentPresence.shared
    var s = Shown()
    s.entries = presence.markersHidden == 0 ? presence.pointings(on: tab.id).filter { !$0.item.pending } : []
    s.keepClear = presence.keepClear[tab.id] ?? [:]
    s.look = MarkerLook(app.palette)
    return s
  }

  private var lastSize: CGSize = .zero

  override func layout() {
    super.layout()
    if bounds.size != lastSize { refresh() }
  }

  private var moves: Bool { AnimationPolicy.app.enabled && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

  private func refresh() {
    lastSize = bounds.size
    let size = bounds.size
    let look = shown.look
    appearance = look.appearance
    let entries = shown.entries
    let clear = shown.keepClear.mapValues { $0.offsetBy(dx: -origin.x, dy: -origin.y) }
    let along = AgentPointPlaces.edgeSigns(entries, viewSize: size)
    let boxes = entries.compactMap { entry -> (id: String, box: CGRect)? in
      entry.item.rect.map { (entry.id, AgentPointingLayout.box(AgentCursorGeometry.viewRect($0, facts: entry.item.facts, viewWidth: size.width))) }
    }
    let placed = AgentPointPlaces.placed(entries, boxes: boxes, viewSize: size, clear: Array(clear.values))
    var seen = Set<String>()
    for entry in entries {
      seen.insert(entry.id)
      let color = AgentPageColor.of(entry.key, entry.item.color, else: look.accent)
      let fresh = views[entry.id]?.serial != entry.serial
      if fresh {
        views[entry.id]?.removeFromSuperview()
        let view = AgentPointingView(palette: app.palette, tabID: tab.id, id: entry.id, serial: entry.serial)
        addSubview(view)
        views[entry.id] = view
      }
      guard let view = views[entry.id] else { continue }
      view.frame = bounds
      view.show(entry.item, color: color, spot: placed[entry.id]?.frame, away: placed[entry.id]?.away ?? false,
                banner: clear["question"], edgeAlong: along[entry.id], viewSize: size, appearing: fresh && moves)
    }
    for (id, view) in views where !seen.contains(id) {
      view.removeFromSuperview()
      views[id] = nil
    }
  }
}

/// Where each tag, note and edge sign goes (`AgentPointOverlay.placed`, `.edgeSigns`), with the app's sizes.
@MainActor
enum AgentPointPlaces {
  static func placed(_ entries: [AgentPresence.PointingBook.Entry], boxes: [(id: String, box: CGRect)], viewSize: CGSize,
                     clear: [CGRect]) -> [String: (frame: CGRect, away: Bool)] {
    let spots = entries.compactMap { entry -> AgentPointingLayout.Spot? in
      guard let text = entry.item.text, entry.item.noteAt == nil, let box = boxes.first(where: { $0.id == entry.id })?.box,
            AgentPointingLayout.offView(box, view: viewSize) == nil else { return nil }
      let beside = besides(entry.item, box, viewSize: viewSize)
      switch entry.item.style {
      case .box:
        return .init(id: entry.id, size: AgentPointingView.tagSize(text: text), box: beside, gap: AgentPointingLayout.tagGap, tag: true)
      case .note, .arrow:
        return .init(id: entry.id, size: AgentPointingView.noteSize(text: text, site: entry.item.site), box: beside,
                     gap: entry.item.style == .arrow ? AgentPointingLayout.arrowGap : AgentPointingLayout.noteGap)
      }
    }
    let frames = AgentPointingLayout.stack(spots, view: viewSize, avoid: clear + boxes.map(\.box))
    var result: [String: (frame: CGRect, away: Bool)] = [:]
    for spot in spots { if let frame = frames[spot.id] { result[spot.id] = (frame, AgentPointingLayout.isAway(frame, from: spot)) } }
    return result
  }

  static func edgeSigns(_ entries: [AgentPresence.PointingBook.Entry], viewSize: CGSize) -> [String: CGFloat] {
    let signs = entries.compactMap { entry -> (id: String, edge: AgentPointingLayout.Edge, along: CGFloat, length: CGFloat)? in
      guard let rect = entry.item.rect else { return nil }
      let box = AgentPointingLayout.box(AgentCursorGeometry.viewRect(rect, facts: entry.item.facts, viewWidth: viewSize.width))
      guard let edge = AgentPointingLayout.offView(box, view: viewSize) else { return nil }
      let side = edge.edge == .top || edge.edge == .bottom
      let length = side ? AgentPointingView.edgeSignWidth(entry.item.text ?? entry.item.agent) : AgentPointingView.edgeSignHeight
      return (entry.id, edge.edge, edge.along, length)
    }
    return AgentPointingLayout.spread(signs, view: viewSize)
  }

  /// The box and what follows the element on its line (a heading's "[edit]"), which a tag or note beside it keeps clear of.
  static func besides(_ entry: AgentPresence.Pointing, _ box: CGRect, viewSize: CGSize) -> CGRect {
    guard let rect = entry.rect, let end = entry.lineEnd, end > rect.maxX else { return box }
    let rest = AgentCursorGeometry.viewRect(CGRect(x: rect.maxX, y: rect.minY, width: end - rect.maxX, height: rect.height),
                                            facts: entry.facts, viewWidth: viewSize.width)
    let right = rest.maxX + AgentPointingLayout.boxOutset
    return right > box.maxX ? CGRect(x: box.minX, y: box.minY, width: right - box.minX, height: box.height) : box
  }
}

/// One pointing (`AgentPointingView`): its box with brackets, its tag or note on the agent's glass and its arrow; or the
/// sign at the view's edge while the box is scrolled out of it.
@MainActor
final class AgentPointingView: NSView {
  private let palette: Palette
  /// Drawn still (a page's screenshot): no fade, no drawing in, no glass.
  private let still: Bool
  let tabID: UUID
  let id: String
  let serial: Int
  private var built = false

  static var tagFont: NSFont { DewType.font(12, weight: .semibold) }
  static var tagHeight: CGFloat { DewType.height(24) }
  static let noteWidth: CGFloat = 320
  static let notePadding: CGFloat = 10
  static var noteFont: NSFont { DewType.font(13, weight: .semibold) }
  static var edgeFont: NSFont { DewType.font(11.5, weight: .semibold) }
  static var edgeSignHeight: CGFloat { DewType.height(22) }
  static let edgeMark: CGFloat = 12
  static let arrowWidth: CGFloat = 4
  static let headLength: CGFloat = 11
  static let headSpread: CGFloat = 0.5

  static func tagSize(text: String) -> CGSize {
    CGSize(width: ceil(AgentPointingText.width(text, tagFont) + 7 + 7 + 20), height: tagHeight)
  }

  static func noteSize(text: String, site: String? = nil) -> CGSize {
    let inner = noteWidth - notePadding * 2 - 7 - 7
    let shown = (site.map { "\($0) · " } ?? "") + text
    let w = min(inner, AgentPointingText.width(shown, noteFont))
    let h = AgentPointingText.height(shown, noteFont, width: w, lines: 4)
    return CGSize(width: ceil(w + 7 + 7 + notePadding * 2), height: ceil(max(h, 16) + 7 + 7))
  }

  static func edgeSignWidth(_ text: String) -> CGFloat { AgentPointingText.width(text, edgeFont) + edgeMark + 5 + 18 }

  init(palette: Palette, tabID: UUID, id: String, serial: Int, still: Bool = false) {
    self.palette = palette
    self.still = still
    self.tabID = tabID
    self.id = id
    self.serial = serial
    super.init(frame: .zero)
    wantsLayer = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// Lays it out afresh (a new layout of the page's pointings); `appearing` fades it in and draws its arrow.
  func show(_ entry: AgentPresence.Pointing, color: NSColor, spot: CGRect?, away: Bool, banner: CGRect?, edgeAlong: CGFloat?,
            viewSize: CGSize, appearing: Bool) {
    subviews.forEach { $0.removeFromSuperview() }
    layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
    let appearance = effectiveAppearance
    let lightEdge = AgentShapes.needsLightEdge(color, appearance: appearance)
    if let rect = entry.rect {
      let box = AgentPointingLayout.box(AgentCursorGeometry.viewRect(rect, facts: entry.facts, viewWidth: viewSize.width))
      if let edge = AgentPointingLayout.offView(box, view: viewSize) {
        edgeSign(edge, text: entry.text ?? entry.agent, color: color, lightEdge: lightEdge, along: edgeAlong, viewSize: viewSize)
      } else {
        let note = Self.noteFrame(entry, box: box, spot: spot, viewSize: viewSize)
        let tag = Self.tagFrame(entry, box: box, spot: spot, viewSize: viewSize)
        let from = entry.fromQuestion ? banner : note ?? tag
        if let from, entry.style == .arrow || entry.fromQuestion || away,
           let arrow = AgentPointingLayout.arrow(from: from, to: box, facingSide: !entry.fromQuestion) {
          drawArrow(arrow, color: color, lightEdge: lightEdge, viewSize: viewSize, draws: appearing)
        }
        drawBox(box, color: color, lightEdge: lightEdge)
        if let tag, let text = entry.text { addTag(text, color: color, frame: tag) }
        if let note, let text = entry.text { addNote(text, site: entry.site, color: color, frame: note) }
      }
    }
    // The whole of it fades in once, on a 0.2 s ease-out.
    if appearing, !built, let layer {
      layer.opacity = 0
      LayerMotion.set(layer, "opacity", to: 1, animation: AnimationPolicy.app(.easeOut(duration: 0.2)))
    }
    built = true
  }

  fileprivate static func noteFrame(_ entry: AgentPresence.Pointing, box: CGRect, spot: CGRect?, viewSize: CGSize) -> CGRect? {
    guard entry.style != .box, let text = entry.text else { return nil }
    let size = Self.noteSize(text: text, site: entry.site)
    if let at = entry.noteAt {
      let p = AgentCursorGeometry.viewPoint(at, facts: entry.facts, viewWidth: viewSize.width)
      return AgentPointingLayout.clamp(CGRect(origin: p, size: size), in: viewSize)
    }
    return spot ?? AgentPointingLayout.note(size: size, box: AgentPointPlaces.besides(entry, box, viewSize: viewSize), view: viewSize,
                                            far: entry.style == .arrow)
  }

  fileprivate static func tagFrame(_ entry: AgentPresence.Pointing, box: CGRect, spot: CGRect?, viewSize: CGSize) -> CGRect? {
    guard entry.style == .box, let text = entry.text else { return nil }
    return spot ?? AgentPointingLayout.tag(size: Self.tagSize(text: text), box: AgentPointPlaces.besides(entry, box, viewSize: viewSize),
                                           view: viewSize)
  }

  // MARK: The box

  /// Corner brackets (2.5 pt, round), a thin dark edge under them on a light page when the color is light, a faint fill
  /// (5 %) and a soft light of the color (35 %, radius 4).
  private func drawBox(_ box: CGRect, color: NSColor, lightEdge: Bool) {
    let radius = min(8, box.height / 2)
    let holder = StillLayer()
    holder.frame = box
    holder.shadowColor = color.cgColor
    holder.shadowOpacity = 0.35
    holder.shadowRadius = 4
    holder.shadowOffset = .zero
    let local = CGRect(origin: .zero, size: box.size)
    let fill = StillLayer()
    Shapes.fill(fill, local, radius: radius)
    fill.backgroundColor = color.withAlphaComponent(0.05).cgColor
    holder.addSublayer(fill)
    let brackets = AgentShapes.brackets(in: local, radius: radius)
    if lightEdge {
      holder.addSublayer(stroke(brackets, color: NSColor.black.withAlphaComponent(0.4).cgColor, width: 2.5 + 1.5))
    }
    holder.addSublayer(stroke(brackets, color: color.cgColor, width: 2.5))
    layer?.addSublayer(holder)
    let probe = NSView(frame: box)
    addSubview(probe)
    ViewAnchors.tag(probe, "agent.point.box.\(tabID.uuidString).\(id)")
  }

  private func stroke(_ path: CGPath, color: CGColor, width: CGFloat) -> CAShapeLayer {
    let s = StillShapeLayer()
    s.path = path
    s.fillColor = nil
    s.strokeColor = color
    s.lineWidth = width
    s.lineCap = .round
    s.lineJoin = .round
    return s
  }

  // MARK: Tag and note

  /// "● Your work email": a dot and the label on the agent's glass.
  private func addTag(_ text: String, color: NSColor, frame: CGRect) {
    let view = AgentPointLabel(palette: palette, still: still, color: color, text: NSAttributedString(string: text, attributes: [.font: Self.tagFont, .foregroundColor: NSColor.labelColor]),
                                   lines: 1, padding: 10, vertical: 0)
    view.frame = frame
    addSubview(view)
    ViewAnchors.tag(view, "agent.point.tag.\(tabID.uuidString).\(id)")
  }

  /// A note: the site first in the secondary color, then the text; up to four lines.
  private func addNote(_ text: String, site: String?, color: NSColor, frame: CGRect) {
    let shown = NSMutableAttributedString()
    if let site { shown.append(NSAttributedString(string: "\(site) · ", attributes: [.font: Self.noteFont, .foregroundColor: NSColor.secondaryLabelColor])) }
    shown.append(NSAttributedString(string: text, attributes: [.font: Self.noteFont, .foregroundColor: NSColor.labelColor]))
    let view = AgentPointLabel(palette: palette, still: still, color: color, text: shown, lines: 4, padding: Self.notePadding, vertical: 7)
    view.frame = frame
    addSubview(view)
    ViewAnchors.tag(view, "agent.point.note.\(tabID.uuidString).\(id)")
  }

  // MARK: The arrow

  /// The arrow's line (its curve from the note, then straight to the end) and its open head.
  fileprivate static func arrowPaths(_ arrow: AgentPointingLayout.Arrow) -> (line: CGPath, head: CGPath) {
    let line = CGMutablePath()
    line.move(to: arrow.start)
    line.addCurve(to: arrow.neck, control1: arrow.control1, control2: arrow.control2)
    line.addLine(to: arrow.end)
    let (end, angle, length) = (arrow.end, arrow.angle, headLength)
    let head = CGMutablePath()
    head.move(to: CGPoint(x: end.x - length * cos(angle - headSpread), y: end.y - length * sin(angle - headSpread)))
    head.addLine(to: end)
    head.addLine(to: CGPoint(x: end.x - length * cos(angle + headSpread), y: end.y - length * sin(angle + headSpread)))
    return (line, head)
  }

  /// A 4 pt felt-tip line in the color (fading in from its start when only its end shows) with an open head; one layer
  /// of ink at 90 %, a soft shadow; the dark edge under it for a light color on a light page. Draws in over 0.35 s.
  private func drawArrow(_ arrow: AgentPointingLayout.Arrow, color: NSColor, lightEdge: Bool, viewSize: CGSize, draws: Bool) {
    let (line, head) = Self.arrowPaths(arrow)
    let end = arrow.end
    let size = CGSize(width: max(1, viewSize.width), height: max(1, viewSize.height))
    let group = StillLayer()
    group.frame = CGRect(origin: .zero, size: size)
    group.opacity = 0.9
    let dark = ColorMath.isDark(effectiveAppearance)
    group.shadowColor = NSColor.black.cgColor
    group.shadowOpacity = dark ? 0.4 : 0.16
    group.shadowRadius = 1.5
    group.shadowOffset = Shadow.offset(down: 0.5, for: group)
    var lines: [CAShapeLayer] = []
    var heads: [CAShapeLayer] = []
    if lightEdge {
      let edgeInk = NSColor.black.withAlphaComponent(0.4).cgColor
      let l = stroke(line, color: edgeInk, width: Self.arrowWidth + 1.5)
      let h = stroke(head, color: edgeInk, width: Self.arrowWidth + 1.5)
      group.addSublayer(l)
      group.addSublayer(h)
      lines.append(l)
      heads.append(h)
    }
    // The ink: a gradient from the start (clear when it fades in) to the end, through the line's stroke.
    let ink = StillGradientLayer()
    ink.frame = group.bounds
    ink.colors = [color.withAlphaComponent(arrow.fades ? 0 : 1).cgColor, color.cgColor, color.cgColor]
    ink.locations = [0, arrow.fades ? 0.35 : 0, 1]
    ink.startPoint = CGPoint(x: arrow.start.x / size.width, y: arrow.start.y / size.height)
    ink.endPoint = CGPoint(x: end.x / size.width, y: end.y / size.height)
    let mask = stroke(line, color: NSColor.black.cgColor, width: Self.arrowWidth)
    mask.frame = group.bounds
    ink.mask = mask
    group.addSublayer(ink)
    lines.append(mask)
    let headInk = stroke(head, color: color.cgColor, width: Self.arrowWidth)
    group.addSublayer(headInk)
    heads.append(headInk)
    layer?.addSublayer(group)
    guard draws, AnimationPolicy.app.enabled else { return }
    // From its note: the line draws in, the head shows once it's there.
    for l in lines {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      l.strokeEnd = 0
      CATransaction.commit()
      LayerMotion.replace(l, "strokeEnd", to: CGFloat(1), animation: AnimationPolicy.app(.easeOut(duration: 0.35)))
    }
    for h in heads { h.isHidden = true }
    DispatchQueue.main.asyncAfter(deadline: .now() + Motion.duration(0.35)) { for h in heads { h.isHidden = false } }
  }

  // MARK: The edge sign

  /// Where the sign for a box past `edge` goes: 22 pt in from the top or bottom edge, at `along` (or the edge's own place),
  /// or against the left or right margin.
  fileprivate static func edgeSignFrame(_ edge: (edge: AgentPointingLayout.Edge, along: CGFloat), text: String, along: CGFloat?,
                                        viewSize: CGSize) -> CGRect {
    let width = ceil(edgeSignWidth(text)), height = edgeSignHeight
    let inset: CGFloat = 22, at = along ?? edge.along
    let center: CGPoint
    switch edge.edge {
    case .top: center = CGPoint(x: at, y: inset)
    case .bottom: center = CGPoint(x: at, y: viewSize.height - inset)
    case .left: center = CGPoint(x: AgentPointingLayout.margin + width / 2, y: at)
    case .right: center = CGPoint(x: viewSize.width - AgentPointingLayout.margin - width / 2, y: at)
    }
    return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
  }

  /// The dart's turn toward the edge (it points up-left unturned).
  fileprivate static func edgeDartDegrees(_ edge: AgentPointingLayout.Edge) -> CGFloat {
    switch edge {
    case .top: return 45
    case .right: return 135
    case .bottom: return 225
    case .left: return -45
    }
  }

  /// The label at the edge the box went past, on the agent's glass, with a small copy of the pointer's dart turned to it.
  private func edgeSign(_ edge: (edge: AgentPointingLayout.Edge, along: CGFloat), text: String, color: NSColor, lightEdge: Bool,
                        along: CGFloat?, viewSize: CGSize) {
    let height = Self.edgeSignHeight
    let sign = NSView(frame: Self.edgeSignFrame(edge, text: text, along: along, viewSize: viewSize))
    sign.wantsLayer = true
    let glass = MarkerGlass(palette: palette, still: still)
    glass.color = color
    glass.frame = sign.bounds
    sign.addSubview(glass)
    // The dart (18 pt, pointing up-left) turned to the edge, at 62 %, in a 12 pt square 9 pt in.
    let degrees = Self.edgeDartDegrees(edge.edge)
    let dart = StillLayer()
    dart.bounds = CGRect(origin: .zero, size: AgentShapes.dartSize)
    dart.position = CGPoint(x: 9 + Self.edgeMark / 2, y: height / 2)
    dart.transform = CATransform3DScale(CATransform3DMakeRotation(degrees * .pi / 180, 0, 0, 1), 0.62, 0.62, 1)
    let path = AgentShapes.dart(at: .zero)
    if lightEdge { dart.addSublayer(stroke(path, color: NSColor.black.withAlphaComponent(0.4).cgColor, width: AgentShapes.dartEdge + 1.5)) }
    let fill = StillShapeLayer()
    fill.path = path
    fill.fillColor = color.cgColor
    dart.addSublayer(fill)
    dart.addSublayer(stroke(path, color: NSColor.white.cgColor, width: AgentShapes.dartEdge))
    sign.layer?.addSublayer(dart)
    dart.zPosition = 10
    let label = Label(labelWithString: text)
    DewType.track(label, 11.5, weight: .semibold)
    label.textColor = .labelColor
    label.lineBreakMode = .byClipping
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: 9 + Self.edgeMark + 5 - 2, y: (height - s.height) / 2, width: s.width, height: s.height)
    sign.addSubview(label)
    addSubview(sign)
    ViewAnchors.tag(sign, "agent.point.edge.\(tabID.uuidString).\(id)")
  }
}

/// A tag's or note's body: the agent's glass, a 7 pt dot in the color by the first line, the text 7 pt after it.
@MainActor
final class AgentPointLabel: NSView {
  private let glass: MarkerGlass
  private let dot = StillLayer()
  private let label: NSTextField
  private let padding: CGFloat
  private let vertical: CGFloat
  private let lines: Int

  init(palette: Palette, still: Bool, color: NSColor, text: NSAttributedString, lines: Int, padding: CGFloat, vertical: CGFloat) {
    glass = MarkerGlass(palette: palette, still: still)
    glass.color = color
    label = lines == 1 ? Label(labelWithAttributedString: text) : WrapLabel(wrappingLabelWithString: "")
    if lines > 1 { label.attributedStringValue = text }
    label.maximumNumberOfLines = lines
    label.lineBreakMode = lines == 1 ? .byClipping : .byTruncatingTail
    self.padding = padding
    self.vertical = vertical
    self.lines = lines
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(glass)
    dot.backgroundColor = color.cgColor
    dot.cornerRadius = 3.5
    layer?.addSublayer(dot)
    dot.zPosition = 10
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func layout() {
    super.layout()
    glass.frame = bounds
    let font = label.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? DewType.font(12)
    let textX = padding + 7 + 7
    let width = max(0, bounds.width - textX - padding)
    if lines == 1 {
      // Centered in the tag.
      let s = label.intrinsicContentSize
      label.frame = CGRect(x: textX - 2, y: (bounds.height - s.height) / 2, width: width + 4, height: s.height)
      dot.frame = CGRect(x: padding, y: bounds.height / 2 - 3.5, width: 7, height: 7)
    } else {
      // From the top, the dot on the first line's baseline (its bottom 0.5 pt under it).
      label.preferredMaxLayoutWidth = width
      label.frame = CGRect(x: textX - 2, y: vertical, width: width + 4, height: max(0, bounds.height - 2 * vertical))
      let baseline = vertical + ceil(font.ascender)
      dot.frame = CGRect(x: padding, y: baseline - 7 + 0.5, width: 7, height: 7)
    }
  }
}

/// What's pointed out on a page, drawn into its own screenshot (`dew screenshot --page --cursor`; `AgentPointDrawing`):
/// the same parts as on screen (`AgentPointingView`'s places and shapes), still and solid, in the palette's appearance,
/// at the image's scale. Painted straight into the picture with Core Graphics, as the agent's pointer is
/// (`AgentCursorDrawing`): the views' layers rendered off screen came out empty, in a window never shown too (no box,
/// tag or note in the --cursor picture, `UIAgentPointTests`).
@MainActor
enum AgentPointDrawing {
  static func draw(_ tabID: UUID, viewSize: CGSize, palette: Palette, scheme: ColorScheme, on image: CGImage) -> CGImage? {
    let entries = AgentPresence.shared.pointings(on: tabID).filter { !$0.item.pending }
    guard !entries.isEmpty, viewSize.width > 0, viewSize.height > 0,
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    // View points (top left) → image pixels (bottom left).
    let scale = CGFloat(image.width) / viewSize.width
    context.translateBy(x: 0, y: CGFloat(image.height))
    context.scaleBy(x: scale, y: -scale)
    let look = MarkerLook(palette)
    let appearance = look.appearance ?? NSAppearance.currentDrawing()
    let along = AgentPointPlaces.edgeSigns(entries, viewSize: viewSize)
    let boxes = entries.compactMap { entry -> (id: String, box: CGRect)? in
      entry.item.rect.map { (entry.id, AgentPointingLayout.box(AgentCursorGeometry.viewRect($0, facts: entry.item.facts, viewWidth: viewSize.width))) }
    }
    let placed = AgentPointPlaces.placed(entries, boxes: boxes, viewSize: viewSize, clear: [])
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    appearance.performAsCurrentDrawingAppearance {
      let painter = Painter(context: context, scale: scale, appearance: appearance, background: look.background)
      for entry in entries {
        let color = AgentPageColor.of(entry.key, entry.item.color, else: look.accent)
        painter.paint(entry.item, color: color, spot: placed[entry.id]?.frame, away: placed[entry.id]?.away ?? false,
                      edgeAlong: along[entry.id], viewSize: viewSize)
      }
    }
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }

  /// One pointing, as `AgentPointingView.show` lays it out, in a top-down context in view points.
  @MainActor
  private struct Painter {
    let context: CGContext
    let scale: CGFloat
    let appearance: NSAppearance
    let background: NSColor

    func paint(_ entry: AgentPresence.Pointing, color: NSColor, spot: CGRect?, away: Bool, edgeAlong: CGFloat?, viewSize: CGSize) {
      guard let rect = entry.rect else { return }
      let lightEdge = AgentShapes.needsLightEdge(color, appearance: appearance)
      let box = AgentPointingLayout.box(AgentCursorGeometry.viewRect(rect, facts: entry.facts, viewWidth: viewSize.width))
      if let edge = AgentPointingLayout.offView(box, view: viewSize) {
        edgeSign(edge, text: entry.text ?? entry.agent, color: color, lightEdge: lightEdge, along: edgeAlong, viewSize: viewSize)
        return
      }
      let note = AgentPointingView.noteFrame(entry, box: box, spot: spot, viewSize: viewSize)
      let tag = AgentPointingView.tagFrame(entry, box: box, spot: spot, viewSize: viewSize)
      // No question's banner over a still page: an arrow from a question has nothing to come from (as on screen without one).
      let from = entry.fromQuestion ? nil : note ?? tag
      if let from, entry.style == .arrow || away,
         let arrow = AgentPointingLayout.arrow(from: from, to: box, facingSide: true) {
        self.arrow(arrow, color: color, lightEdge: lightEdge)
      }
      self.box(box, color: color, lightEdge: lightEdge)
      if let tag, let text = entry.text {
        label(NSAttributedString(string: text, attributes: [.font: AgentPointingView.tagFont, .foregroundColor: NSColor.labelColor]),
              in: tag, color: color, lines: 1, padding: 10, vertical: 0)
      }
      if let note, let text = entry.text {
        let shown = NSMutableAttributedString()
        if let site = entry.site {
          shown.append(NSAttributedString(string: "\(site) · ", attributes: [.font: AgentPointingView.noteFont, .foregroundColor: NSColor.secondaryLabelColor]))
        }
        shown.append(NSAttributedString(string: text, attributes: [.font: AgentPointingView.noteFont, .foregroundColor: NSColor.labelColor]))
        label(shown, in: note, color: color, lines: 4, padding: AgentPointingView.notePadding, vertical: 7)
      }
    }

    /// Corner brackets (2.5 pt, round) with the thin dark edge under them for a light color on a light page, the faint
    /// fill (5 %) and the color's soft light (35 %, radius 4).
    private func box(_ box: CGRect, color: NSColor, lightEdge: Bool) {
      let radius = min(8, box.height / 2)
      context.saveGState()
      context.setShadow(offset: .zero, blur: 4 * scale, color: color.withAlphaComponent(0.35).cgColor)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.addPath(Shapes.continuous(box, radius: radius))
      context.setFillColor(color.withAlphaComponent(0.05).cgColor)
      context.fillPath()
      let brackets = AgentShapes.brackets(in: box, radius: radius)
      if lightEdge { stroke(brackets, NSColor.black.withAlphaComponent(0.4).cgColor, width: 2.5 + 1.5) }
      stroke(brackets, color.cgColor, width: 2.5)
      context.endTransparencyLayer()
      context.restoreGState()
    }

    /// The 4 pt felt-tip line (fading in from its start when only its end shows) with its open head, the ink at 90 %.
    private func arrow(_ arrow: AgentPointingLayout.Arrow, color: NSColor, lightEdge: Bool) {
      let (line, head) = AgentPointingView.arrowPaths(arrow)
      let width = AgentPointingView.arrowWidth
      context.saveGState()
      context.setAlpha(0.9)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      if lightEdge {
        let edge = NSColor.black.withAlphaComponent(0.4).cgColor
        stroke(line, edge, width: width + 1.5)
        stroke(head, edge, width: width + 1.5)
      }
      context.saveGState()
      context.addPath(line)
      context.setLineWidth(width)
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.replacePathWithStrokedPath()
      context.clip()
      let colors = [color.withAlphaComponent(arrow.fades ? 0 : 1).cgColor, color.cgColor, color.cgColor] as CFArray
      let locations: [CGFloat] = [0, arrow.fades ? 0.35 : 0, 1]
      if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: locations) {
        context.drawLinearGradient(gradient, start: arrow.start, end: arrow.end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
      }
      context.restoreGState()
      stroke(head, color.cgColor, width: width)
      context.endTransparencyLayer()
      context.restoreGState()
    }

    /// A tag's or note's body: the solid agent glass (the palette's background, the color at 25 % over it), a 7 pt dot
    /// in the color by the first line, the text 7 pt after it (one line centered, or up to `lines` from the top).
    private func label(_ text: NSAttributedString, in frame: CGRect, color: NSColor, lines: Int, padding: CGFloat, vertical: CGFloat) {
      glass(frame, color: color)
      let font = (text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil) ?? DewType.font(12)
      let textX = frame.minX + padding + 7 + 7
      let width = max(0, frame.maxX - padding - textX)
      let dot: CGRect
      if lines == 1 {
        let height = ceil(font.ascender - font.descender + font.leading)
        text.draw(with: CGRect(x: textX, y: frame.minY + (frame.height - height) / 2, width: width, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        dot = CGRect(x: frame.minX + padding, y: frame.midY - 3.5, width: 7, height: 7)
      } else {
        text.draw(with: CGRect(x: textX, y: frame.minY + vertical, width: width, height: max(0, frame.height - 2 * vertical)),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        let baseline = frame.minY + vertical + ceil(font.ascender)
        dot = CGRect(x: frame.minX + padding, y: baseline - 7 + 0.5, width: 7, height: 7)
      }
      context.setFillColor(color.cgColor)
      context.fillEllipse(in: dot)
    }

    /// The label at the edge the box went past, on the solid glass, with the small dart turned to the edge.
    private func edgeSign(_ edge: (edge: AgentPointingLayout.Edge, along: CGFloat), text: String, color: NSColor, lightEdge: Bool,
                          along: CGFloat?, viewSize: CGSize) {
      let frame = AgentPointingView.edgeSignFrame(edge, text: text, along: along, viewSize: viewSize)
      glass(frame, color: color)
      context.saveGState()
      context.translateBy(x: frame.minX + 9 + AgentPointingView.edgeMark / 2, y: frame.midY)
      context.rotate(by: AgentPointingView.edgeDartDegrees(edge.edge) * .pi / 180)
      context.scaleBy(x: 0.62, y: 0.62)
      context.translateBy(x: -AgentShapes.dartSize.width / 2, y: -AgentShapes.dartSize.height / 2)
      let dart = AgentShapes.dart(at: .zero)
      if lightEdge { stroke(dart, NSColor.black.withAlphaComponent(0.4).cgColor, width: AgentShapes.dartEdge + 1.5) }
      context.addPath(dart)
      context.setFillColor(color.cgColor)
      context.fillPath()
      stroke(dart, NSColor.white.cgColor, width: AgentShapes.dartEdge)
      context.restoreGState()
      let font = AgentPointingView.edgeFont
      let height = ceil(font.ascender - font.descender + font.leading)
      let x = frame.minX + 9 + AgentPointingView.edgeMark + 5
      NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        .draw(with: CGRect(x: x, y: frame.midY - height / 2, width: max(0, frame.maxX - x), height: height),
              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// `MarkerGlass` still: the palette's background, solid, the color at a quarter of its alpha over it.
    private func glass(_ frame: CGRect, color: NSColor) {
      let path = Shapes.continuous(frame, radius: Metrics.tabRowCornerRadius)
      context.addPath(path)
      context.setFillColor(background.cgColor(in: appearance))
      context.fillPath()
      context.addPath(path)
      context.setFillColor(color.withAlphaComponent(color.alphaComponent * 0.25).cgColor)
      context.fillPath()
    }

    private func stroke(_ path: CGPath, _ color: CGColor, width: CGFloat) {
      context.addPath(path)
      context.setStrokeColor(color)
      context.setLineWidth(width)
      context.setLineCap(.round)
      context.setLineJoin(.round)
      context.strokePath()
    }
  }
}
