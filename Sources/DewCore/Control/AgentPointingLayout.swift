import CoreGraphics
import Foundation

/// Where a pointing's parts go in the page's view (points, top left): the tag on its box, a note beside it or away from
/// it, the arrow between, and a sign at the view's edge while the box is scrolled out of it. Parts stay inside the view
/// (`margin` in from its edges) and off what Dew shows there (`avoid`: the agent's marker, a question's banner).
public enum AgentPointingLayout {
  public static let margin: CGFloat = 8
  /// Between a box and its note; an arrow's note goes `arrowGap` away.
  public static let noteGap: CGFloat = 12
  public static let arrowGap: CGFloat = 96
  /// Between a box and the tag beside it.
  public static let tagGap: CGFloat = 8
  /// An arrow longer than `arrowLongest` (from a question's banner across the page) shows only its last `arrowStub`; the
  /// last `arrowNeck` of every arrow is straight, so its head sits on the line.
  public static let arrowLongest: CGFloat = 260
  public static let arrowStub: CGFloat = 170
  public static let arrowNeck: CGFloat = 16
  /// How far out from the element its box is drawn.
  public static let boxOutset: CGFloat = 5

  /// The box drawn round an element's box.
  public static func box(_ element: CGRect) -> CGRect { element.insetBy(dx: -boxOutset, dy: -boxOutset) }

  /// The tag: beside the box on its right, level with it, so it never covers a field's own label
  /// above the field's left end; where that doesn't fit whole in the view and off `avoid`, at the box's top right corner,
  /// outside it (above, else below, else inside its top).
  public static func tag(size: CGSize, box: CGRect, view: CGSize, avoid: [CGRect] = []) -> CGRect {
    let beside = CGRect(x: box.maxX + tagGap, y: box.midY - size.height / 2, width: size.width, height: size.height)
    let inView = CGRect(origin: .zero, size: view).insetBy(dx: margin, dy: margin)
    if inView.contains(beside) && fits(beside, view: view, avoid: avoid) { return beside }
    let x = box.maxX - size.width
    let candidates = [
      CGRect(x: x, y: box.minY - size.height - 4, width: size.width, height: size.height),
      CGRect(x: x, y: box.maxY + 4, width: size.width, height: size.height),
      CGRect(x: x + 4, y: box.minY + 4, width: size.width, height: size.height),
    ].map { clamp($0, in: view, vertically: false) }
    let rows = margin...max(margin, view.height - margin)
    let room = candidates.first { rows.contains($0.minY) && rows.contains($0.maxY) && fits($0, view: view, avoid: avoid) }
    return room ?? clamp(candidates[0], in: view)
  }

  /// The note: beside the box (right, left, below, above), the first place it fits whole in the view off the box and
  /// `avoid`; else the one that hides least of the box, kept in the view. `far`, for an arrow: off a corner first
  /// (below right, above right, below left, above left), `arrowGap` away, so the arrow has a length to read as one.
  public static func note(size: CGSize, box: CGRect, view: CGSize, avoid: [CGRect] = [], far: Bool = false) -> CGRect {
    let gap = far ? arrowGap : noteGap
    let midY = box.midY - size.height / 2, midX = box.midX - size.width / 2
    let beside = [
      CGPoint(x: box.maxX + gap, y: midY),
      CGPoint(x: box.minX - gap - size.width, y: midY),
      CGPoint(x: midX, y: box.maxY + gap),
      CGPoint(x: midX, y: box.minY - gap - size.height),
    ]
    let d = gap * 0.6
    let corners = [
      CGPoint(x: box.maxX + d - size.width * 0.4, y: box.maxY + d),
      CGPoint(x: box.maxX + d - size.width * 0.4, y: box.minY - d - size.height),
      CGPoint(x: box.minX - d - size.width * 0.6, y: box.maxY + d),
      CGPoint(x: box.minX - d - size.width * 0.6, y: box.minY - d - size.height),
    ]
    let spots = far ? corners + beside : beside
    let rects = spots.map { CGRect(origin: $0, size: size) }
    let inView = CGRect(origin: .zero, size: view).insetBy(dx: margin, dy: margin)
    if let whole = rects.first(where: { inView.contains($0) && !$0.intersects(box) && fits($0, view: view, avoid: avoid) }) {
      return whole
    }
    // Nowhere whole: kept in the view, hiding as little of the box as can be.
    return rects.map { clamp($0, in: view) }.min { overlap($0, box) < overlap($1, box) } ?? clamp(rects[0], in: view)
  }

  /// A tag or note to place with the others on its page (`stack`): its size, the box it's beside (with what follows the
  /// element on its line), how far off it sits (`tagGap`, `noteGap`, `arrowGap`), and whether it's a tag.
  public struct Spot: Equatable, Sendable {
    public var id: String
    public var size: CGSize
    public var box: CGRect
    public var gap: CGFloat
    public var tag: Bool

    public init(id: String, size: CGSize, box: CGRect, gap: CGFloat, tag: Bool = false) {
      self.id = id
      self.size = size
      self.box = box
      self.gap = gap
      self.tag = tag
    }
  }

  /// Between two tags or notes one above the other.
  public static let stackGap: CGFloat = 8
  /// How far a note moved off its box sits off it, and the notes its leader passes: room for the leader to run between
  /// the boxes and those notes. The others stay beside their boxes as they were.
  public static let leaderRoom: CGFloat = 40

  /// Where a page's tags and notes go: in the order of what they point
  /// at, top to bottom, then left to right, whatever order they came in. Each starts beside its own box, level with it, on
  /// the first side with room (right, else left, else above or below), off `avoid` and the other boxes; then, in that
  /// order, each goes down just enough to clear the ones before it and never starts above the one before. A run that ends
  /// below the view moves up together, order kept. A note moved off its box gets a short leader to it (`isAway`); it
  /// and the tags and notes its leader passes sit `leaderRoom` off their boxes, so the leader runs between them and the
  /// boxes. The rest keep their own gap.
  public static func stack(_ spots: [Spot], view: CGSize, avoid: [CGRect] = []) -> [String: CGRect] {
    let close = place(spots, view: view, avoid: avoid)
    var roomy: Set<String> = []
    for spot in spots where !spot.tag {
      guard let frame = close[spot.id], isAway(frame, from: spot) else { continue }
      roomy.insert(spot.id)
      // Where its leader runs: from the box's right to the note, between their heights.
      let top = min(spot.box.minY, frame.minY), bottom = max(spot.box.maxY, frame.maxY)
      let lane = CGRect(x: spot.box.maxX, y: top, width: max(1, frame.maxX - spot.box.maxX), height: bottom - top)
      for other in spots where other.id != spot.id && (close[other.id].map { $0.intersects(lane) } ?? false) {
        roomy.insert(other.id)
      }
    }
    guard !roomy.isEmpty else { return close }
    return place(spots.map { spot in
      var moved = spot
      if roomy.contains(spot.id) { moved.gap = max(spot.gap, leaderRoom) }
      return moved
    }, view: view, avoid: avoid)
  }

  static func place(_ spots: [Spot], view: CGSize, avoid: [CGRect]) -> [String: CGRect] {
    let order = spots.sorted { ($0.box.minY, $0.box.minX, $0.id) < ($1.box.minY, $1.box.minX, $1.id) }
    let boxes = spots.map(\.box)
    var placed: [CGRect] = []
    for spot in order {
      var r = start(spot, view: view, avoid: avoid + boxes)
      r.origin.y = max(r.minY, margin, placed.last?.minY ?? margin)
      for _ in 0...(avoid.count + boxes.count + placed.count) {
        let fixed = (avoid + boxes).filter { $0.intersects(r) }.map { $0.maxY + 4 }
        let stacked = placed.filter { $0.insetBy(dx: -stackGap, dy: -stackGap).intersects(r) }.map { $0.maxY + stackGap }
        guard let below = (fixed + stacked).max() else { break }
        r.origin.y = below
      }
      placed.append(r)
    }
    // Off the bottom: up, the last first, each staying above the ones after it.
    let bottom = view.height - margin
    for i in placed.indices.reversed() {
      var limit = bottom - placed[i].height
      for j in placed.indices where j > i {
        limit = min(limit, placed[j].minY)
        if placed[j].minX < placed[i].maxX + stackGap && placed[i].minX < placed[j].maxX + stackGap {
          limit = min(limit, placed[j].minY - stackGap - placed[i].height)
        }
      }
      if placed[i].minY > limit { placed[i].origin.y = max(margin, limit) }
    }
    return Dictionary(uniqueKeysWithValues: zip(order.map(\.id), placed))
  }

  /// Moved far enough above or below its box (`stack`) that it needs a leader to read as its.
  public static func isAway(_ frame: CGRect, from spot: Spot) -> Bool {
    let reach = noteGap + 6
    return frame.minY > spot.box.maxY + reach || frame.maxY < spot.box.minY - reach
  }

  /// Where a spot starts, before the others move it: beside its box on the right, level with it (as in the reference
  /// layout), else on the left, nearer for an arrow's note if that's what fits; a tag above its top right corner; else
  /// below. The first that's in the view across and off `avoid`; else the first in the view across.
  static func start(_ spot: Spot, view: CGSize, avoid: [CGRect]) -> CGRect {
    let size = spot.size, box = spot.box
    let y = box.midY - size.height / 2
    var spots: [CGPoint] = []
    for gap in spot.gap > noteGap ? [spot.gap, noteGap] : [spot.gap] {
      spots += [CGPoint(x: box.maxX + gap, y: y), CGPoint(x: box.minX - gap - size.width, y: y)]
    }
    if spot.tag, box.minY - size.height - 4 >= margin { spots.append(CGPoint(x: box.maxX - size.width, y: box.minY - size.height - 4)) }
    spots.append(CGPoint(x: spot.tag ? box.maxX - size.width : box.midX - size.width / 2, y: box.maxY + (spot.tag ? 4 : noteGap)))
    let rects = spots.map { CGRect(origin: $0, size: size) }
    let across = margin...max(margin, view.width - margin)
    let wide = rects.filter { across.contains($0.minX) && across.contains($0.maxX) }
    return wide.first { fits($0, view: view, avoid: avoid) } ?? wide.first ?? clamp(rects.last!, in: view, vertically: false)
  }

  /// A swoosh: a curve from `start` (via `control1`, `control2`) to `neck`, then straight on to `end`, where the head goes.
  public struct Arrow: Equatable, Sendable {
    public var start: CGPoint
    public var control1: CGPoint
    public var control2: CGPoint
    public var neck: CGPoint
    public var end: CGPoint
    /// The direction it arrives in, radians (for the head): square to the box's edge.
    public var angle: CGFloat
    /// Only the end of a longer line: it fades in from `start`.
    public var fades: Bool
  }

  /// An arrow from `source`'s edge (a note, or a question's banner) to the box's, `nil` when they touch. It leaves the
  /// source square to its edge and lands square to the box's, 4 pt off it, the last `arrowNeck` straight. Longer than
  /// `arrowLongest`, only its last `arrowStub` shows, its tail aimed back at the source so it doesn't seem to come from
  /// nowhere, and it never crosses the page.
  /// `facingSide`: a note's arrow leaves the note's side facing the box and ends on the box's side facing the note
  /// (`facingEnd`); a question's
  /// arrow from the banner keeps landing where the line from the box's middle meets its edge.
  public static func arrow(from source: CGRect, to box: CGRect, facingSide: Bool = false) -> Arrow? {
    guard !source.insetBy(dx: -2, dy: -2).intersects(box) else { return nil }
    // A note's leaves from its side facing the box too, so one stacked under another doesn't cut up through it.
    let leaves = facingSide ? facingEnd(of: source, from: box, outset: 0)
      : edgePoint(of: source, toward: CGPoint(x: box.midX, y: box.midY))
    let end = facingSide ? facingEnd(of: box, from: source, outset: 4)
      : edgePoint(of: box, toward: CGPoint(x: source.midX, y: source.midY), outset: 4)
    let n2 = normal(of: box.insetBy(dx: -4, dy: -4), at: end)
    let whole = hypot(end.x - leaves.x, end.y - leaves.y)
    let fades = whole > arrowLongest
    let back = CGVector(dx: (leaves.x - end.x) / max(1, whole), dy: (leaves.y - end.y) / max(1, whole))
    let start = fades ? CGPoint(x: end.x + back.dx * arrowStub, y: end.y + back.dy * arrowStub) : leaves
    let n1 = fades ? CGVector(dx: -back.dx, dy: -back.dy) : normal(of: source, at: leaves)
    let length = max(1, hypot(end.x - start.x, end.y - start.y))
    let neckLength = min(arrowNeck, length * 0.2)
    let neck = CGPoint(x: end.x + n2.dx * neckLength, y: end.y + n2.dy * neckLength)
    let reach = length - neckLength
    let control1 = CGPoint(x: start.x + n1.dx * reach * 0.45, y: start.y + n1.dy * reach * 0.45)
    let control2 = CGPoint(x: neck.x + n2.dx * reach * 0.4, y: neck.y + n2.dy * reach * 0.4)
    return Arrow(start: start, control1: control1, control2: control2, neck: neck, end: end,
                 angle: atan2(-n2.dy, -n2.dx), fades: fades)
  }

  /// Where an arrow from `source` lands on `box`: on the side that faces it (by its middle),
  /// in the middle part of that side, never at a corner. Aimed at the box's center, an arrow from a note below-right of
  /// a wide field ends at its bottom edge, right over the field under it, and reads as pointing at either.
  static func facingEnd(of box: CGRect, from source: CGRect, outset: CGFloat) -> CGPoint {
    let y = min(max(source.midY, box.minY + box.height * 0.3), box.maxY - box.height * 0.3)
    let x = min(max(source.midX, box.minX + box.width * 0.3), box.maxX - box.width * 0.3)
    if source.midX >= box.maxX { return CGPoint(x: box.maxX + outset, y: y) }
    if source.midX <= box.minX { return CGPoint(x: box.minX - outset, y: y) }
    return source.midY >= box.maxY ? CGPoint(x: x, y: box.maxY + outset) : CGPoint(x: x, y: box.minY - outset)
  }

  /// The outward normal of `rect`'s edge nearest `point`.
  static func normal(of rect: CGRect, at point: CGPoint) -> CGVector {
    let edges = [(abs(point.x - rect.minX), CGVector(dx: -1, dy: 0)), (abs(point.x - rect.maxX), CGVector(dx: 1, dy: 0)),
                 (abs(point.y - rect.minY), CGVector(dx: 0, dy: -1)), (abs(point.y - rect.maxY), CGVector(dx: 0, dy: 1))]
    return edges.min { $0.0 < $1.0 }!.1
  }

  /// Which edge of the view a box out of it lies beyond, and where along that edge its sign goes; nil when some of it is
  /// in view.
  public enum Edge: String, Sendable, Equatable { case top, bottom, left, right }

  public static func offView(_ box: CGRect, view: CGSize) -> (edge: Edge, along: CGFloat)? {
    let bounds = CGRect(origin: .zero, size: view)
    guard !box.intersects(bounds) else { return nil }
    let alongX = min(max(box.midX, margin + 40), view.width - margin - 40)
    let alongY = min(max(box.midY, margin + 20), view.height - margin - 20)
    if box.maxY <= 0 { return (.top, alongX) }
    if box.minY >= view.height { return (.bottom, alongX) }
    if box.maxX <= 0 { return (.left, alongY) }
    return (.right, alongY)
  }

  /// Edge signs side by side: those on one edge (each `along` it, `length` long) spread apart so none covers another, in
  /// the order they lie, kept off the corners as `offView` keeps one. Returns where each one's middle goes along its edge.
  public static func spread(_ signs: [(id: String, edge: Edge, along: CGFloat, length: CGFloat)], view: CGSize, gap: CGFloat = 6)
    -> [String: CGFloat] {
    var out: [String: CGFloat] = [:]
    for edge in [Edge.top, .bottom, .left, .right] {
      let row = signs.filter { $0.edge == edge }.sorted { ($0.along, $0.id) < ($1.along, $1.id) }
      guard !row.isEmpty else { continue }
      let span = edge == .top || edge == .bottom ? view.width : view.height
      let lowest = margin, highest = span - margin
      // Left to right, each after the last; then back from the far end if that ran over.
      var ends: [(CGFloat, CGFloat)] = []
      var next = lowest
      for sign in row {
        let start = max(next, sign.along - sign.length / 2)
        ends.append((start, start + sign.length))
        next = start + sign.length + gap
      }
      var limit = highest
      for i in ends.indices.reversed() where ends[i].1 > limit {
        let length = ends[i].1 - ends[i].0
        ends[i] = (limit - length, limit)
        limit = ends[i].0 - gap
      }
      for (sign, end) in zip(row, ends) { out[sign.id] = (end.0 + end.1) / 2 }
    }
    return out
  }

  // MARK: Helpers

  public static func clamp(_ rect: CGRect, in view: CGSize, vertically: Bool = true) -> CGRect {
    var r = rect
    r.origin.x = min(max(r.minX, margin), max(margin, view.width - margin - r.width))
    if vertically { r.origin.y = min(max(r.minY, margin), max(margin, view.height - margin - r.height)) }
    return r
  }

  static func fits(_ rect: CGRect, view: CGSize, avoid: [CGRect]) -> Bool {
    !avoid.contains { $0.intersects(rect) }
  }

  static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    return i.isNull ? 0 : i.width * i.height
  }

  /// Where the line from `rect`'s center toward `point` leaves it, `outset` beyond its edge.
  static func edgePoint(of rect: CGRect, toward point: CGPoint, outset: CGFloat = 0) -> CGPoint {
    let r = rect.insetBy(dx: -outset, dy: -outset)
    let c = CGPoint(x: r.midX, y: r.midY)
    let dx = point.x - c.x, dy = point.y - c.y
    guard dx != 0 || dy != 0 else { return c }
    let sx = dx == 0 ? CGFloat.infinity : (r.width / 2) / abs(dx)
    let sy = dy == 0 ? CGFloat.infinity : (r.height / 2) / abs(dy)
    let s = min(sx, sy)
    return CGPoint(x: c.x + dx * s, y: c.y + dy * s)
  }
}
