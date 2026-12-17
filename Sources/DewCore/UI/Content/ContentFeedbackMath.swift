import CoreGraphics
import Foundation

/// Find-in-page copy.
public enum FindInPageCopy {
  /// Counting stops at 1000; past it the label says "More than 1000 matches".
  public static let maxMatches = 1000

  /// Match label next to the field: "N of M matches" / "No matches" / "More than 1000 matches";
  /// `nil` before the first result (no label; ‹ › are there, off).
  public static func matchLabel(for result: FindResult?) -> String? {
    guard let result else { return nil }
    if result.matchCount > maxMatches { return "More than \(maxMatches) matches" }
    if result.matchCount <= 0 { return "No matches" }
    let ordinal = min(max(result.activeMatchOrdinal, 1), result.matchCount)
    return "\(ordinal) of \(result.matchCount) matches"
  }

  /// ‹ › are disabled with no match.
  public static func canStep(_ result: FindResult?) -> Bool {
    (result?.matchCount ?? 0) > 0
  }
}

/// Depth layout of the toast stack.
///
/// Toasts are listed oldest first; `position` counts from the newest (0 = front card). At rest older cards
/// shrink by 5 % per step, peek `amount · scale` points above the next one and fade out beyond the third;
/// hovering fans them out with 10 pt gaps at full size.
public enum ToastStackLayout {
  /// `PresentedViewModel.APP_MARGIN`.
  public static let margin: CGFloat = 8
  public static let hoveredSpacing: CGFloat = 10

  public static func position(index: Int, count: Int) -> Int { count - 1 - index }

  public static func scale(position: Int, hovered: Bool) -> CGFloat {
    hovered ? 1 : 1 - 0.05 * CGFloat(position)
  }

  public static func opacity(position: Int, hovered: Bool) -> Double {
    if hovered { return 1 }
    return position > 2 ? 0 : Double(scale(position: position, hovered: false))
  }

  /// Visible strip of an older card above the next one (before scaling).
  public static func peekAmount(position: Int) -> CGFloat {
    position == 0 ? margin : max(-5, margin - margin * 0.5 * CGFloat(position - 1))
  }

  /// Bottom padding of the card at `index` (negative = the next card overlaps it); `height` is its unscaled height.
  public static func bottomPadding(index: Int, count: Int, hovered: Bool, height: CGFloat) -> CGFloat {
    guard index != count - 1 else { return 0 }
    if hovered { return hoveredSpacing }
    let position = position(index: index, count: count)
    return peekAmount(position: position) * scale(position: position, hovered: false) - height
  }
}

/// Relative time of download rows.
public enum RelativeTimeCopy {
  /// `unitsStyle`: `.short` ("2 hr. ago", a list's quiet line) or `.full` ("2 hours ago", an answer's time).
  public static func string(for date: Date, now: Date = Date(), locale: Locale = .current,
                            unitsStyle: RelativeDateTimeFormatter.UnitsStyle = .short) -> String {
    if abs(date.timeIntervalSince(now)) < 60 { return "a few seconds ago" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = unitsStyle
    formatter.locale = locale
    return formatter.localizedString(for: date, relativeTo: now.addingTimeInterval(1))
  }
}

/// Where needs-you cards sit: a column at the window's top right,
/// under the top bar, its trailing edge `inset` inside the pages' (the main and side cards), as tall as reaches the window's
/// bottom inset or the first composer under it (`ToastPlacement`'s areas), whichever is higher.
public enum NeedsYouPlacement {
  public static let width: CGFloat = 350

  public static let inset: CGFloat = 12
  public static let gap: CGFloat = 8

  /// Design rule K3's buttons on a corner card: at least this wide each, this far apart.
  public static let buttonMin: CGFloat = 128
  public static let buttonSpacing: CGFloat = 8
  /// A corner card's split button's room each side of its words (the dialog's is 15): an agent's `Allow this session ⌄`
  /// and its `Don't allow` fit side by side at one width on a 350 card (156 each), the words centered either way.
  public static let splitPadding: CGFloat = 6

  /// Design rule K3 for a corner card's way out and main answer that sit together (its ⌄ inside the main button): one
  /// width, filling the row (`(width - buttonSpacing) / 2`, 160 each on the card's 328, so they line up with the text's
  /// edges), never under the wider one's words or `buttonMin` (else design rule K3 breaks: an agent's `Don't allow` at
  /// 93 beside `Allow this session ⌄` at 175). Where two of that don't fit `width` (a long main answer, `Always allow
  /// every site ⌄`), the main answer keeps its words and the way out takes the rest of the row, never under its own
  /// words. Either may be missing (0): the other alone, at least `buttonMin`. An unbounded `width` (asked for its ideal
  /// size) fills nothing: the two at that one width.
  public static func pairWidths(decline: CGFloat?, main: CGFloat?, in width: CGFloat) -> (decline: CGFloat, main: CGFloat) {
    guard let decline, let main else {
      return (decline.map { max(buttonMin, $0) } ?? 0, main.map { max(buttonMin, $0) } ?? 0)
    }
    let each = max(buttonMin, decline, main)
    if 2 * each + buttonSpacing <= width + 0.5 {
      let fill = width.isFinite ? max(each, (width - buttonSpacing) / 2) : each
      return (fill, fill)
    }
    let rest = width - main - buttonSpacing
    return (max(decline, rest), main)
  }

  /// The column's frame (top-left origin): `width` wide at the top right of `pages`, below `topBar`'s bottom, down to
  /// `inset` above the window's bottom.
  public static func column(window size: CGSize, topBar: CGRect, pages: CGRect, width: CGFloat = width) -> CGRect {
    let top = max(topBar.maxY, pages.minY) + inset
    let trailing = pages.maxX - inset
    return CGRect(x: trailing - width, y: top, width: width, height: max(0, size.height - top - inset))
  }

  /// The column in a mini-window: at its page's top right, `inset` inside it, at most the page's width less two
  /// insets wide.
  public static func miniWindowColumn(page: CGRect) -> CGRect {
    let width = min(Self.width, max(0, page.width - 2 * inset))
    return CGRect(x: page.maxX - inset - width, y: page.minY + inset, width: width, height: max(0, page.height - 2 * inset))
  }

  /// How tall the cards may be in `column`: to its bottom, or `gap` above the top of the highest area under its top
  /// that it would cover (a composer the cards never cover; `scrolling inside when taller`).
  public static func height(in column: CGRect, avoiding: [CGRect]) -> CGFloat {
    let bottom = avoiding.filter { $0.width > 0 && $0.height > 0 && $0.intersects(column) && $0.minY > column.minY }
      .map { $0.minY - gap }.min() ?? column.maxY
    return max(0, min(bottom, column.maxY) - column.minY)
  }

  /// What of each card's frame takes clicks: its part inside the column's `viewport` (what the scroll view shows), none
  /// for a card scrolled out of it (a click below the clamped stack reaches the page).
  public static func visible(_ frames: [CGRect], in viewport: CGRect) -> [CGRect] {
    frames.map { $0.intersection(viewport) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
  }

  /// The cards whose place changed between two orders of a column (top first): new ones, and ones another card moved
  /// (one came up above, the list reordered). Their answers wait the double-click guard again.
  public static func moved<ID: Hashable>(from old: [ID], to new: [ID]) -> [ID] {
    new.enumerated().filter { index, id in old.firstIndex(of: id) != index }.map(\.element)
  }

  /// How many of a column's cards show (at most `most`, fewer when their height doesn't fit, the rest behind "+N
  /// more"): the most of the first cards whose `heights`, `gap` apart, with the "+N more" row (`moreRow`, its gap
  /// included) under them when any of the `total` stay behind, fit in `room`. Always at least one (it scrolls inside). A
  /// height not measured yet (nil) counts as fitting, so a new card is drawn and measured before it's judged.
  public static func shownCount(heights: [CGFloat?], total: Int, room: CGFloat, most: Int = 3, moreRow: CGFloat) -> Int {
    var used: CGFloat = 0
    var count = 0
    for height in heights.prefix(min(most, total)) {
      let next = used + (count > 0 ? gap : 0) + (height ?? 0)
      let behind = total > count + 1
      if count > 0, next + (behind ? moreRow : 0) > room { break }
      used = next
      count += 1
    }
    return max(min(1, total), count)
  }

  /// A card's top-left corner moved on screen without its place in the column changing (a resize slides the column
  /// sideways, a card above it grew or went, the column scrolled): its answers wait the guard again. Either axis counts;
  /// less than a point is layout rounding, not a move.
  public static func shifted(from old: CGPoint, to new: CGPoint) -> Bool {
    abs(new.x - old.x) >= 1 || abs(new.y - old.y) >= 1
  }
}

/// Where the toast stack sits: at the window's bottom center, moved up just enough that its cards keep clear of a chat's
/// composer: a toast never covers a composer (else a page closed with Undo, then New chat, leaves "Marked as done" over
/// its agent menu). Elsewhere it stays where it was. Over the Agents hub's composer it centers on the composer's
/// column, not the window.
public enum ToastPlacement {
  /// Something at a chat's bottom a toast keeps clear of: its frame, and the area it's part of (a chat's composer and the
  /// suggestion chips above it, while they show: one area, so a toast never sits between them).
  public struct Avoid: Equatable, Sendable {
    public var frame: CGRect
    public var group: String?
    /// The stack centers on it (the Agents hub's composer, over its frosted picture).
    public var centers: Bool
    public init(frame: CGRect, group: String? = nil, centers: Bool = false) {
      self.frame = frame
      self.group = group
      self.centers = centers
    }
  }

  /// An area a toast keeps clear of, and whether the stack centers on it (any of its marks does).
  public struct Area: Equatable, Sendable {
    public var frame: CGRect
    public var centers: Bool
  }

  /// The areas a toast keeps clear of: each group's frames as one (their union), the others each on its own; empty
  /// frames (a view not laid out, chips with nothing to show) left out.
  public static func regions(_ avoids: [Avoid]) -> [Area] {
    var alone: [Area] = []
    var grouped: [String: Area] = [:]
    for avoid in avoids where avoid.frame.width > 0 && avoid.frame.height > 0 {
      if let group = avoid.group {
        grouped[group] = grouped[group].map { Area(frame: $0.frame.union(avoid.frame), centers: $0.centers || avoid.centers) }
          ?? Area(frame: avoid.frame, centers: avoid.centers)
      } else {
        alone.append(Area(frame: avoid.frame, centers: avoid.centers))
      }
    }
    return alone + grouped.keys.sorted().compactMap { grouped[$0] }
  }

  public static func areas(_ avoids: [Avoid]) -> [CGRect] { regions(avoids).map(\.frame) }

  /// The stack's center when an area it centers on shows (the hub's composer): that area's middle, the one under the
  /// window's center else the widest, kept so `width` stays `margin` inside the window. Nil: the window's center.
  public static func centerX(in size: CGSize, areas: [Area], width: CGFloat = 350,
                             margin: CGFloat = ToastStackLayout.margin) -> CGFloat? {
    let centering = areas.filter(\.centers).map(\.frame)
    let middle = size.width / 2
    guard let area = centering.first(where: { $0.minX <= middle && middle <= $0.maxX }) ?? centering.max(by: { $0.width < $1.width })
    else { return nil }
    let half = width / 2 + margin
    guard size.width >= 2 * half else { return middle }
    return min(max(area.midX, half), size.width - half)
  }

  /// The stack's cards: `width` wide, centered on `centerX` (else the window), their bottom `margin` above the window's
  /// bottom, moved up by `lift`.
  public static func cardsFrame(in size: CGSize, cardsHeight: CGFloat, lift: CGFloat = 0, width: CGFloat = 350,
                                margin: CGFloat = ToastStackLayout.margin + 5, centerX: CGFloat? = nil) -> CGRect {
    CGRect(x: (centerX ?? size.width / 2) - width / 2, y: size.height - margin - lift - cardsHeight, width: width, height: cardsHeight)
  }

  /// How far the stack moves up so its cards cover none of `avoiding` (composers' frames, top-left origin, the window's
  /// coordinates): their bottom `margin` above the top of the highest one they'd cover (the gap they keep from the
  /// window's bottom). 0 when they cover none.
  public static func lift(in size: CGSize, cardsHeight: CGFloat, avoiding: [CGRect], width: CGFloat = 350,
                          margin: CGFloat = ToastStackLayout.margin + 5, centerX: CGFloat? = nil) -> CGFloat {
    guard cardsHeight > 0 else { return 0 }
    var lift: CGFloat = 0
    // Moved up past one, it can meet another above it: one round each at most.
    for _ in 0...avoiding.count {
      let cards = cardsFrame(in: size, cardsHeight: cardsHeight, lift: lift, width: width, margin: margin, centerX: centerX)
      let covered = avoiding.filter { $0.width > 0 && $0.height > 0 && $0.intersects(cards) }
      guard let top = covered.map(\.minY).min() else { return lift }
      lift = max(lift, size.height - top)
    }
    return lift
  }
}
