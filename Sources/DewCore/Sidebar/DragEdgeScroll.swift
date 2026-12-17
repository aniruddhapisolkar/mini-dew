import CoreGraphics

/// The page list scrolls under a dragged page held on its top or bottom edge, in slim zones: on each part's section
/// label (Main's under the workspace title, reaching up into the room under it; the Side section's between Main's pages
/// and its own), and along the list's bottom edge, a little past it. None is on Main's last pages: the Side section's
/// label scrolls Main down for a page coming down onto it, and the Side section up for one coming up onto it. An empty
/// Side section's label too, to stay consistent: over it the page is on Main's last rows, and only the split screen's
/// drop area under it takes the page there. The slot under the pointer follows the rows as they go by, and what's under
/// the pointer stays where a release drops the page. The deeper into a zone, the faster.
///
/// A zone scrolls once the pointer has stayed in it a moment (`startDelay`), so passing through it by accident leaves
/// the list where it is. A pointer the zone came under without moving (a drag starting in it, the list moving under it,
/// `DragStartShift`) waits for a move first. A zone whose part is at its end that way is no zone.
public enum DragEdgeScroll {
  public enum Edge: Equatable, Sendable { case top, bottom }

  /// A label's zone: the label and `pastLabel` under it, as tall as the Side section's label (34 pt) and that; Main's
  /// label is shorter (under the workspace title, 26 pt), and its zone reaches 8 pt above the list into the room there.
  public static let labelZoneHeight: CGFloat = 38
  public static let pastLabel: CGFloat = 4
  /// The list's bottom zone: 23 pt over its last rows (a row is 40 pt) and 9 pt past its edge.
  public static let bottomZoneHeight: CGFloat = 23
  public static let bottomZoneOverhang: CGFloat = 9
  /// How long the pointer stays in a zone before the list scrolls (`Tracker`), as the split screen's drop area waits.
  public static let startDelay: Double = 0.25
  /// How far a pointer the zone came under has to move before the wait starts.
  public static let armingMove: CGFloat = 3
  /// Points per second at a zone's inner edge (2 rows) and at its outer edge (20 rows).
  public static let minimumSpeed: CGFloat = 80
  public static let maximumSpeed: CGFloat = 800
  /// A part shorter than this has no zones (they would take most of it; a short part only scrolls by a few points as
  /// the drag's rows come in).
  public static let minimumPartHeight: CGFloat = 3 * labelZoneHeight

  /// One part of the list, top to bottom in the window (y grows down).
  public struct Part: Equatable, Sendable {
    public var id: Int
    public var top: CGFloat
    public var bottom: CGFloat
    /// The height of the section label on its top edge (its first row, or the copy stuck there); 0 without one.
    public var labelHeight: CGFloat
    /// Whether it has rows above or below the ones in view.
    public var canScrollUp: Bool
    public var canScrollDown: Bool
    public init(id: Int, top: CGFloat, bottom: CGFloat, labelHeight: CGFloat = 0, canScrollUp: Bool = true,
                canScrollDown: Bool = true) {
      self.id = id
      self.top = top
      self.bottom = bottom
      self.labelHeight = labelHeight
      self.canScrollUp = canScrollUp
      self.canScrollDown = canScrollDown
    }

    var scrolls: Bool { (canScrollUp || canScrollDown) && bottom - top >= DragEdgeScroll.minimumPartHeight }
  }

  /// Where a page held scrolls a part, and which way: up the list at `.top`, down at `.bottom`.
  public struct Zone: Equatable, Sendable {
    public var part: Int
    public var edge: Edge
    public var top: CGFloat
    public var bottom: CGFloat
    /// Whether its part has rows that way.
    public var canScroll: Bool

    public func contains(_ y: CGFloat) -> Bool { y >= top && y <= bottom }
    /// How deep `y` is in it the way it scrolls: 0 on its inner edge, its height on its outer one.
    public func depth(of y: CGFloat) -> CGFloat { edge == .top ? bottom - y : y - top }
  }

  /// The zones of `parts` (top to bottom) that scroll: each one's on its label, and at its bottom edge the next part's
  /// label, or the list's bottom zone.
  public static func zones(_ parts: [Part]) -> [Zone] {
    var zones: [Zone] = []
    for (i, part) in parts.enumerated() where part.scrolls {
      let top = labelZone(of: part)
      zones.append(Zone(part: part.id, edge: .top, top: top.top, bottom: top.bottom, canScroll: part.canScrollUp))
      let next = i + 1 < parts.count ? parts[i + 1] : nil
      let bottom: (top: CGFloat, bottom: CGFloat)
      if let next, next.labelHeight > 0 {
        bottom = labelZone(of: next)
      } else {
        bottom = (part.bottom - bottomZoneHeight, part.bottom + (next == nil ? bottomZoneOverhang : 0))
      }
      zones.append(Zone(part: part.id, edge: .bottom, top: bottom.top, bottom: bottom.bottom, canScroll: part.canScrollDown))
    }
    return zones
  }

  /// How far under its last row a point in a part is still on that row. Scrolled to its end, a part can show a fraction
  /// of a point more than its rows (the Side section: 260 pt in view of a 259.6 pt part), so the point half a point
  /// inside its bottom edge (`dragHitY`, a page held in the bottom zone) fell under the last row, on no row: the slot
  /// went, and the list, at its end, never tracked the still pointer again, so a release canceled the drop. Real room
  /// under a short list's rows stays room.
  public static let rowsEndSlack: CGFloat = 1

  /// `y` in a part's rows (from their top) to find the row under: within `rowsEndSlack` past the rows' end, the last row.
  public static func rowY(_ y: CGFloat, rowsEnd: CGFloat) -> CGFloat {
    y >= rowsEnd && y < rowsEnd + rowsEndSlack ? rowsEnd - 0.5 : y
  }

  private static func labelZone(of part: Part) -> (top: CGFloat, bottom: CGFloat) {
    guard part.labelHeight > 0 else { return (part.top, part.top + bottomZoneHeight) }
    let bottom = part.top + part.labelHeight + pastLabel
    return (bottom - labelZoneHeight, bottom)
  }

  /// Points per second `depth` points into a zone `height` points deep: slow at its inner edge, quickening outward.
  public static func speed(depth: CGFloat, in height: CGFloat) -> CGFloat {
    let t = min(1, max(0, depth / max(1, height)))
    return minimumSpeed + (maximumSpeed - minimumSpeed) * t * t
  }

  /// Follows the pointer through one drag and says how fast the list scrolls under it.
  public struct Tracker: Sendable {
    /// The zone the pointer is in (its part's id and edge).
    private var zone: (part: Int, edge: Edge)?
    /// When the wait in it started; nil while the pointer the zone came under hasn't moved.
    private var waitingSince: Double?
    /// Where that pointer was when the zone came under it.
    private var restY: CGFloat = 0
    /// The pointer's last y, nil before the first.
    private var lastY: CGFloat?
    public private(set) var isScrolling = false
    /// The pointer is in a zone: waiting, or scrolling.
    public var isInZone: Bool { zone != nil }
    /// The zone the pointer is in, waiting or scrolling.
    public var currentZone: (part: Int, edge: Edge)? { zone }

    public init() {}

    /// The scroll velocity for the pointer at `y` over `parts` (nil when it's off the list's column) at time `now`
    /// (seconds): points per second, negative up the list, for the part `part`; nil when the list stays.
    public mutating func update(pointerY y: CGFloat, parts: [Part]?, now: Double) -> (part: Int, velocity: CGFloat)? {
      defer { lastY = y }
      let here = parts.map(DragEdgeScroll.zones)?.filter { $0.canScroll && $0.contains(y) } ?? []
      guard let found = here.first(where: { $0.part == zone?.part && $0.edge == zone?.edge }) ?? pick(here, at: y) else {
        zone = nil
        isScrolling = false
        return nil
      }
      if zone?.part != found.part || zone?.edge != found.edge {
        // Moved into it: the wait starts. Put there (the drag starting in it, the list moving under a still pointer): not
        // until the pointer moves.
        zone = (found.part, found.edge)
        isScrolling = false
        let moved = lastY.map { abs($0 - y) > 0.5 } ?? false
        waitingSince = moved ? now : nil
        restY = y
      } else if waitingSince == nil, abs(y - restY) >= DragEdgeScroll.armingMove {
        waitingSince = now
      }
      if !isScrolling, let since = waitingSince, now - since >= DragEdgeScroll.startDelay - 1e-9 { isScrolling = true }
      guard isScrolling else { return nil }
      let speed = DragEdgeScroll.speed(depth: found.depth(of: y), in: found.bottom - found.top)
      return (found.part, found.edge == .top ? -speed : speed)
    }

    /// One of the zones `y` is in. The Side section's label is two, Main's bottom zone and the Side section's top one: a
    /// page coming down onto it scrolls Main down, one coming up onto it the Side section up; one put there, the part
    /// it's nearer.
    private func pick(_ zones: [Zone], at y: CGFloat) -> Zone? {
      guard zones.count > 1 else { return zones.first }
      let down = if let lastY, abs(lastY - y) > 0.5 { lastY < y } else { y < (zones[0].top + zones[0].bottom) / 2 }
      return zones.first { ($0.edge == .bottom) == down } ?? zones[0]
    }
  }
}

/// A page picked up low in the list (in the bottom quarter of Main's part) moves the list up as the drag starts, by the
/// room the split screen's drop area takes on the list's bottom edge, so the drop area doesn't cover the page's own
/// place and the pages around it. The pointer stays where it is, over the rows that were under it lower down or over
/// the drop area (which then waits a moment before it takes the page, `DragController.splitDropAreaDelay`).
public enum DragStartShift {
  /// The bottom quarter of Main's part.
  public static let bottomFraction: CGFloat = 0.25

  /// How far Main scrolls down as the drag starts, before it's clamped to the list's end; nil to stay.
  /// - Parameters:
  ///   - rowMidY: the middle of the picked-up page's row, from the top of Main's part, before the drag.
  ///   - partHeight: Main's part's height before the drag.
  ///   - rowShift: how far the drag's rows moved that row down in the list (Main's label and "Drop here to lock" come in
  ///     above it).
  ///   - partShrink: how much shorter Main's part is with the drag's Side section under it (the drop area's room).
  /// Every row then shows `partShrink` higher than before the drag.
  public static func scroll(rowMidY: CGFloat, partHeight: CGFloat, rowShift: CGFloat, partShrink: CGFloat) -> CGFloat? {
    guard partHeight > 0, rowMidY >= partHeight * (1 - bottomFraction), rowMidY <= partHeight else { return nil }
    let scroll = rowShift + partShrink
    return scroll > 0.5 ? scroll : nil
  }
}
