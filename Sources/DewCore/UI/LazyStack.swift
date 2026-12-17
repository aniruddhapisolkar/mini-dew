import CoreGraphics

/// A scrolling list that makes its rows only on or near its visible part, as `LazyVStack` does: its rows stacked top to
/// bottom, each as tall as it measured once made and as tall as estimated before; which rows are near enough to make; and
/// where to scroll once made rows took their own heights, so what the person reads doesn't move.
public enum LazyStack {
  /// The rows within `margin` of the visible part, by index: one unbroken run (empty when none are). `rows` are each
  /// row's top and bottom, top to bottom, none above the one before it.
  public static func near(_ rows: [ClosedRange<CGFloat>], visible: ClosedRange<CGFloat>, margin: CGFloat) -> Range<Int> {
    let top = visible.lowerBound - margin, bottom = visible.upperBound + margin
    // The first row whose bottom reaches the top, then the first after it whose top is past the bottom.
    var lo = 0, hi = rows.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if rows[mid].upperBound < top { lo = mid + 1 } else { hi = mid }
    }
    let first = lo
    hi = rows.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if rows[mid].lowerBound <= bottom { lo = mid + 1 } else { hi = mid }
    }
    return first..<max(first, lo)
  }

  /// What stays where it is while rows take their own heights: the list's end, when it shows (scrolled to within a
  /// point of `end`, the scroll that shows it, or past it), as far past it as it was; else the first row in the visible
  /// part that the person has seen (`seen`: made before, not standing in at an estimate), or the first row in it when
  /// none is, by index, and how far its top is from the visible part's top (negative: above it); nothing in an empty
  /// list.
  public enum Keep: Equatable {
    case end(past: CGFloat)
    case row(Int, offset: CGFloat)
    case none
  }

  public static func keep(_ rows: [ClosedRange<CGFloat>], scrolledTo y: CGFloat, end: CGFloat, height: CGFloat = 0,
                          seen: (Int) -> Bool = { _ in true }) -> Keep {
    if y >= end - 1 { return .end(past: y - end) }
    guard let first = rows.firstIndex(where: { $0.upperBound > y }) ?? rows.indices.last else { return .none }
    // A row first made now moves the rows under it as it takes its own height: the row kept is one already shown.
    let index = rows[first...].indices.first { seen($0) && rows[$0].lowerBound < y + max(0, height) } ?? first
    return .row(index, offset: rows[index].lowerBound - y)
  }

  /// Where to scroll so `keep` is where it was, the rows now at `rows` and the list's end at `end`: within 0...`end`
  /// for a kept row (never past the end), nil when nothing is kept.
  public static func scroll(keeping keep: Keep, _ rows: [ClosedRange<CGFloat>], end: CGFloat) -> CGFloat? {
    switch keep {
    case .end(let past): return max(0, end + past)
    case .row(let index, let offset):
      guard rows.indices.contains(index) else { return nil }
      return min(max(0, end), max(0, rows[index].lowerBound - offset))
    case .none: return nil
    }
  }

  /// About how tall words are before they're laid out: each paragraph's lines at `charWidth` a character across `width`
  /// (one at least), `maxLines` at most when it's more than 0, `lineHeight` each, `paragraphGap` between paragraphs.
  public static func estimatedTextHeight(_ text: String, width: CGFloat, charWidth: CGFloat, lineHeight: CGFloat,
                                         paragraphGap: CGFloat = 0, maxLines: Int = 0) -> CGFloat {
    let perLine = max(1, Int(max(1, width) / max(1, charWidth)))
    var lines = 0, paragraphs = 0
    for paragraph in text.split(separator: "\n", omittingEmptySubsequences: true) {
      paragraphs += 1
      lines += max(1, (paragraph.count + perLine - 1) / perLine)
    }
    lines = max(1, lines)
    if maxLines > 0 { return CGFloat(min(lines, maxLines)) * lineHeight }
    return CGFloat(lines) * lineHeight + CGFloat(max(0, paragraphs - 1)) * paragraphGap
  }
}
