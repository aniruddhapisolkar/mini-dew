import AppKit

/// Where the card goes: below the control, else above it, to its right or left, each `gap` off it (off whatever in
/// `avoid` it's inside), inside the screen and clear of `avoid`; the first that fits. With nothing to point at, under the window's top, centered.
public enum GuideCardPlacement {
  public static let gap: CGFloat = 14

  public static func place(size: NSSize, near target: NSRect?, in window: NSRect, screen: NSRect, avoid: [NSRect],
                           gap: CGFloat = gap) -> NSRect {
    guard let control = target else {
      return NSRect(x: window.midX - size.width / 2, y: window.maxY - 90 - size.height, width: size.width, height: size.height)
    }
    // A control inside something the card must not cover (Lazy Search's field in its panel): the card goes around that.
    let box = avoid.filter { $0.intersects(control) }.reduce(control) { $0.union($1) }
    // Up to the screen's edge: the panel's own room round the card is the margin, and a card that can slide that far
    // lets its notch reach a small control near the edge.
    func clampX(_ x: CGFloat) -> CGFloat { min(max(x, screen.minX), screen.maxX - size.width) }
    func clampY(_ y: CGFloat) -> CGFloat { min(max(y, screen.minY), screen.maxY - size.height) }
    let candidates = [
      NSRect(x: clampX(box.midX - size.width / 2), y: box.minY - gap - size.height, width: size.width, height: size.height),
      NSRect(x: clampX(box.midX - size.width / 2), y: box.maxY + gap, width: size.width, height: size.height),
      NSRect(x: box.maxX + gap, y: clampY(box.midY - size.height / 2), width: size.width, height: size.height),
      NSRect(x: box.minX - gap - size.width, y: clampY(box.midY - size.height / 2), width: size.width, height: size.height),
    ]
    for frame in candidates where screen.contains(frame) && !avoid.contains(where: { $0.intersects(frame) }) { return frame }
    for frame in candidates where screen.contains(frame) && !frame.intersects(control) { return frame }
    return candidates[0]
  }

  /// The card's edge that faces the control, as the card draws it (top is the top on screen).
  public enum Edge: Sendable, Equatable { case top, bottom, leading, trailing }

  /// The notch on the card's edge that faces the control (deliberately a notch, not a drawn arrow, which looks
  /// hand-made): which edge, and how far along it the tip goes, from the card's left (top and bottom edges) or top
  /// (the sides), aimed at the control's middle and kept `margin` from the card's corners (in the middle of a side too
  /// short for that). Nil when the card overlaps the control (nothing to point across). `card` and `control` in screen
  /// coordinates (y up).
  public static func notch(card: NSRect, control: NSRect, margin: CGFloat) -> (edge: Edge, offset: CGFloat)? {
    guard !card.intersects(control) else { return nil }
    func along(_ value: CGFloat, length: CGFloat) -> CGFloat {
      length < margin * 2 ? length / 2 : min(max(value, margin), length - margin)
    }
    if card.minY >= control.maxY { return (.bottom, along(control.midX - card.minX, length: card.width)) }
    if card.maxY <= control.minY { return (.top, along(control.midX - card.minX, length: card.width)) }
    if card.minX >= control.maxX { return (.leading, along(card.maxY - control.midY, length: card.height)) }
    return (.trailing, along(card.maxY - control.midY, length: card.height))
  }
}
