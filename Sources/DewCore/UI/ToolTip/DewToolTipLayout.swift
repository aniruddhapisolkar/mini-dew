import Foundation

/// Side of the control a tooltip appears on. `trailing` is the control's right (the app is left to right only).
public enum DewToolTipSide: Sendable, Equatable {
  case below, above, trailing, leading

  var opposite: DewToolTipSide {
    switch self {
    case .below: .above
    case .above: .below
    case .trailing: .leading
    case .leading: .trailing
    }
  }

  var isVertical: Bool { self == .below || self == .above }
}

/// Bubble measurements (the page rows' glass emboss, no tip).
public enum DewToolTipMetrics {
  /// The page rows', the toasts' and the update card's corner.
  public static let cornerRadius = Metrics.tabRowCornerRadius
  /// From the control's edge (or its row's, `dewToolTipLane`) to the bubble.
  public static let gap: CGFloat = 6
  /// Closest the bubble comes to the screen's edge.
  public static let screenMargin: CGFloat = 4
  /// Room around the bubble in its window for the emboss's shadow (drawn up to 8 pt past the shape).
  public static let pad: CGFloat = 8
  /// Widest a tooltip's text gets before it wraps.
  public static let maxTextWidth: CGFloat = 280
}

/// Where a tooltip's bubble goes for a body of a given size next to a control (all in screen points, y up).
///
/// The side is the call site's (a top bar button's tooltip goes below, a workspace tile's beside it), on the opposite
/// side when it doesn't fit there, never on the other axis. Along the control's edge it is centered on the control, and
/// slid just enough to stay on the screen. Next to a control in a row (`lane`: a page row's ✓ and lock), the bubble
/// keeps clear of the whole row on the side's axis, so it never covers the row's other buttons; with no room past the
/// row on either side, it keeps clear of the control alone. It never covers its control: with no room on either side
/// of that, there is no tooltip.
public struct DewToolTipLayout: Equatable, Sendable {
  /// The bubble.
  public var bubble: CGRect
  /// Its window: the bubble and the room for its shadow.
  public var window: CGRect
  /// The side of the control the bubble is on.
  public var side: DewToolTipSide

  public static func place(body s: CGSize, anchor a: CGRect, lane: CGRect? = nil, screen v: CGRect, side preferred: DewToolTipSide)
    -> Self? {
    let m = DewToolTipMetrics.self
    let gap = m.gap, margin = m.screenMargin
    guard s.width <= v.width - 2 * margin, s.height <= v.height - 2 * margin else { return nil }
    // What the bubble keeps clear of on the side's axis.
    func placed(clearing e: CGRect) -> Self? {
      func room(_ side: DewToolTipSide) -> CGFloat {
        switch side {
        case .below: (e.minY - gap) - (v.minY + margin)
        case .above: (v.maxY - margin) - (e.maxY + gap)
        case .trailing: (v.maxX - margin) - (e.maxX + gap)
        case .leading: (e.minX - gap) - (v.minX + margin)
        }
      }
      let need = preferred.isVertical ? s.height : s.width
      let side: DewToolTipSide
      if room(preferred) >= need {
        side = preferred
      } else if room(preferred.opposite) >= need {
        side = preferred.opposite
      } else {
        return nil
      }

      func clamp(_ x: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { max(low, min(x, high)) }
      var x: CGFloat, y: CGFloat
      if side.isVertical {
        x = clamp(a.midX - s.width / 2, v.minX + margin, v.maxX - margin - s.width)
        y = side == .below ? e.minY - gap - s.height : e.maxY + gap
      } else {
        y = clamp(a.midY - s.height / 2, v.minY + margin, v.maxY - margin - s.height)
        x = side == .trailing ? e.maxX + gap : e.minX - gap - s.width
      }
      // On whole points, as AppKit puts a window: the text is crisp, and the bubble is where this says.
      x = x.rounded()
      y = y.rounded()
      let bubble = CGRect(x: x, y: y, width: s.width, height: s.height)
      return .init(bubble: bubble, window: bubble.insetBy(dx: -m.pad, dy: -m.pad), side: side)
    }
    if let lane, let layout = placed(clearing: a.union(lane)) { return layout }
    return placed(clearing: a)
  }

  /// The visible frame of the screen the control is on: the one holding its center (a window can span two displays),
  /// else `fallback` (the window's screen).
  public static func screen(for anchor: CGRect, screens: [(frame: CGRect, visible: CGRect)], fallback: CGRect?) -> CGRect? {
    let center = CGPoint(x: anchor.midX, y: anchor.midY)
    return screens.first { $0.frame.contains(center) }?.visible ?? fallback
  }
}

/// What kind of tooltip it is, for when it shows.
public enum DewToolTipKind: Sendable, Equatable {
  /// A control's name and shortcut.
  case hint
  /// A "?" icon's explanation: the person pointed at it to ask.
  case info
  /// The whole of a text that's cut off (a page's title in its row).
  case reveal
}

/// When a tooltip shows after the pointer comes over its control. 0.3 s for a hint (1.5 s with "Reduce hints"), 0.3 s
/// for a "?" icon's explanation, 0.8 s for a cut-off text (rows are under the pointer all the time). Moving along a row
/// of buttons, the next hint shows at once, as macOS's tooltips do: while one is up, or within half a second of one
/// going away as the pointer left its control. Not with "Reduce hints", not for a control inside a row, and not after a
/// click, a key or a scroll took the last one away.
public struct DewToolTipTiming: Equatable, Sendable {
  public static let warmWindow: TimeInterval = 0.5
  /// When the last hint went away as the pointer left its control.
  public private(set) var lastHidAt: TimeInterval?

  public init() {}

  /// - Parameters:
  ///   - inRow: the control is inside a row (`dewToolTipLane`): its tooltip always waits. A row's ✓ and lock slide in
  ///     under the pointer as it moves down the page list, and a bubble would pop out beside every row on the way.
  ///   - anotherShown: another hint is up right now.
  public func delay(for kind: DewToolTipKind, reduceHints: Bool, now: TimeInterval, inRow: Bool = false, anotherShown: Bool = false)
    -> TimeInterval {
    let warm = !reduceHints && !inRow && (anotherShown || lastHidAt.map { now - $0 >= 0 && now - $0 < Self.warmWindow } == true)
    switch kind {
    case .hint: return reduceHints ? 1.5 : warm ? 0 : 0.3
    case .info: return warm ? 0 : 0.3
    case .reveal: return reduceHints ? 1.5 : 0.8
    }
  }

  /// How long a tooltip stays up while the pointer rests on its control, so that a parked pointer doesn't keep one
  /// over the page for ever (macOS's go after about 10 s): 5 s for a hint, 10 s for a text to read (a cut-off title,
  /// a "?" icon's explanation).
  public static func lifetime(for kind: DewToolTipKind) -> TimeInterval { kind == .hint ? 5 : 10 }

  /// A shown hint went away as the pointer left its control.
  public mutating func hid(at now: TimeInterval) { lastHidAt = now }

  /// A click, a key, a scroll or a modal took the tooltip away: the next one waits again.
  public mutating func reset() { lastHidAt = nil }
}
