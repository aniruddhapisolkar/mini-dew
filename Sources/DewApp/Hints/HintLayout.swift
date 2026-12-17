import AppKit
import DewCore

// The Tips cards' shape and place: what decides where a card goes, how big its clear room is and what its outline is. A
// card's side is a `HintCardSide` and a unit point a unit `CGPoint`; the outline is a `CGPath` in top-left coordinates.

/// A card's edge facing its control.
enum HintCardSide: Equatable {
  case top, bottom, leading, trailing
}

/// Where a card is in its life: what its entrance and exit animate between (UI/Hints/HintCardView.swift's `HintStage`).
enum HintStage: Equatable {
  /// Placed, before its entrance.
  case hidden
  case shown
  /// Fading out: dismissed, timed out or withdrawn.
  case leaving
  /// The person just did what it teaches: a ✓ takes the words' place for a moment.
  case mastered
  /// Then it shrinks toward its control ("going home").
  case home
}

/// Card measurements (`HintCardMetrics`). Corners follow Dew's formula (a floating card, continuous); the tip is
/// the tooltip bubble's soft tip at the tooltip's own size.
enum HintCardTip: Equatable {
  case centered(CGFloat)
  case corner(atEnd: Bool)
}

enum HintCardMetrics {
  static let cornerRadius: CGFloat = 14
  /// A continuous corner has barely bent this far from its end: a tip's foot can stand there.
  static var cornerFlat: CGFloat { cornerRadius * 0.8 }
  /// From the card's edge to the tip's point; half the tip's base, its soft feet included; and along the edge, from
  /// where a corner tail leaves it to the corner: the tooltip bubble's.
  static let tipLength: CGFloat = 7
  static let tipHalfWidth: CGFloat = 9
  static let tailLength: CGFloat = 22
  /// Between the tip's point and the control: under a top-bar control, and beside a row (enough to clear the sidebar's
  /// edge and its shadow cleanly).
  static let tipGap: CGFloat = 5
  static let rowTipGap: CGFloat = 8
  /// Under a top-bar control the tip stands this far from the card's left edge, so the card runs right, over the
  /// page's top, and leaves the sidebar under the control in sight.
  static let tipInset: CGFloat = 32
  /// Between a card with no tip and its control's ring.
  static let plainGap: CGFloat = 10
  /// How much larger than itself a card starts its entrance, and how far it comes up when it rises.
  static let settleScale: CGFloat = 1.04
  static let rise: CGFloat = 6
  /// Closest a card comes to the window's or the screen's edge.
  static let margin: CGFloat = 8
  /// A card's width, and the room inside its edge.
  static var width: CGFloat { HintLook.width }
  static var padding: CGFloat { HintLook.padding }
  /// A card's text column.
  static var textWidth: CGFloat { width - 2 * padding }
  /// A card's text column where the card has to fit the sidebar (the tour's Workspaces, under the row).
  static var narrowTextWidth: CGFloat { min(width, 300) - 2 * padding }
  /// A card with a line stays 40 pt from what it points at.
  static let apart: CGFloat = 40
  /// The line: straight when the card and the control are nearly level, else two rounded corners of this radius.
  static let lineCorner: CGFloat = 20
  /// A line leaving a ring sideways turns this far from it, with corners this round.
  static let lineBend: CGFloat = 10
  /// How far inside the page card a line's upright run turns when it would otherwise run along the card's edge.
  static let lineClear: CGFloat = 10
  static let lineBendCorner: CGFloat = 8
  /// The ring stands this far outside its control.
  static let ringOutset: CGFloat = 3
  /// A card beside a row hangs from it: its tip points at the row from the title's first line.
  static let titleLine: CGFloat = 29
  /// The tour card's title, from the card's top to the title's middle: the line enters the card there.
  static let tourTitleLine: CGFloat = padding + 6 + 10 + 16
}

/// The line from the card to the ring: along `horizontal` from the card's edge, to the ring's.
struct HintLine: Equatable {
  var start: CGPoint
  var end: CGPoint
  var horizontal: Bool
  /// Where a line with two corners turns (across its way); nil: halfway.
  var bend: CGFloat?
}

/// Clear room round a card in its panel: what its entrance needs and no more (`HintRoom`).
struct HintRoom: Equatable {
  var top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0

  /// The room a card of `size` needs growing out of `home` (in its unit square): the entrance starts it `settleScale`
  /// larger from there, so next to nothing on the side its control is on. A hair more right and down for the emboss's
  /// shadow; `rises`: the entrance that comes up from below.
  static func around(_ size: CGSize, home: CGPoint, rises: Bool, extra: CGFloat = 0) -> HintRoom {
    let grow = HintCardMetrics.settleScale - 1
    return HintRoom(top: ceil(grow * home.y * size.height) + 2 + extra, left: ceil(grow * home.x * size.width) + 2 + extra,
                    bottom: ceil(grow * (1 - home.y) * size.height) + 4 + (rises ? HintCardMetrics.rise : 0) + extra,
                    right: ceil(grow * (1 - home.x) * size.width) + 4 + extra)
  }
}

/// Where a card goes and what ties it to its control, in the window's coordinates from its top left (`HintPlacement`).
struct HintPlacement: Equatable {
  /// The card, its tip included.
  var card: CGRect
  /// The card's edge facing the control, and where its tip sits on it; nil: no tip.
  var side: HintCardSide?
  var tip: HintCardTip?
  /// The ring round the control, and its corner radius; nil: none.
  var target: CGRect?
  var targetRadius: CGFloat = 0
  /// The control is lit with the rows' tint instead of ringed, this much of it; nil: ringed.
  var plate: Double?
  var line: HintLine?
  /// Where the card is tied to its control, in the card's unit square: the card grows out of there, and a mastered hint
  /// shrinks back to it.
  var home = CGPoint(x: 0.5, y: 0.5)

  /// On whole points: a control's frame that wobbles by a fraction doesn't move the card.
  func rounded() -> HintPlacement {
    var placement = self
    placement.card = CGRect(x: card.minX.rounded(), y: card.minY.rounded(), width: card.width.rounded(), height: card.height.rounded())
    return placement
  }
}

/// Places a card.
enum HintCardLayout {
  /// Which side of its control a card wants: vertical (below, over it for a control in a bottom bar) or trailing.
  enum Preference { case vertical, trailing }

  /// Right by the control, with the bubble's tip (`tip`) or without. `minTrailingX`: a trailing card starts no further
  /// left than this (clear of the sidebar's other controls, level with its edge). `verticalTipInset`: how far from a
  /// vertical card's left edge its tip stands (`HintCardMetrics.tipInset` by default).
  static func beside(body: CGSize, anchor a: CGRect, bounds b: CGRect, prefers: Preference, tip hasTip: Bool,
                     minTrailingX: CGFloat? = nil, verticalTipInset: CGFloat = HintCardMetrics.tipInset) -> HintPlacement {
    let m = HintCardMetrics.self
    let length = hasTip ? m.tipLength : 0
    // All four corners stay rounded: the tip is kept on the flat part of the edge, never a corner tail.
    func tipAt(_ offset: CGFloat, along edge: CGFloat) -> HintCardTip {
      let inset = m.cornerFlat + m.tipHalfWidth
      guard edge >= inset * 2 else { return .centered(edge / 2) }
      return .centered(min(max(offset, inset), edge - inset))
    }
    func reach(_ gap: CGFloat) -> CGFloat { (hasTip ? gap : m.plainGap) + length }
    let fitsBelow = a.maxY + reach(m.tipGap) + body.height <= b.maxY
    let fitsAbove = a.minY - reach(m.rowTipGap) - body.height >= b.minY
    let trailingOriginX = max(a.maxX + reach(m.rowTipGap), (minTrailingX ?? 0) + length)
    let fitsTrailing = trailingOriginX + body.width <= b.maxX
    let fitsLeading = a.minX - reach(m.rowTipGap) - body.width >= b.minX
    // Beside a sidebar control unless neither side has room (a narrow window): then under or over it.
    let vertical = prefers == .vertical || !(fitsTrailing || fitsLeading)
    var placement: HintPlacement
    if vertical {
      let below = fitsBelow || !fitsAbove
      let gap = hasTip ? (below ? m.tipGap : m.rowTipGap) : m.plainGap
      // The control over the card's left part: the card runs right from it.
      let x = max(min(a.midX - verticalTipInset, b.maxX - body.width), b.minX)
      let y = below ? a.maxY + gap : a.minY - gap - length - body.height
      placement = HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height + length))
      let along = min(max(a.midX - x, 0), body.width)
      if hasTip {
        placement.side = below ? .top : .bottom
        placement.tip = tipAt(a.midX - x, along: body.width)
      }
      placement.home = CGPoint(x: along / body.width, y: below ? 0 : 1)
    } else {
      let trailing = fitsTrailing || !fitsLeading
      let gap = hasTip ? m.rowTipGap : m.plainGap
      let y = max(min(a.midY - m.titleLine, b.maxY - body.height), b.minY)
      let x = trailing ? max(a.maxX + gap, minTrailingX ?? 0) : a.minX - gap - length - body.width
      placement = HintPlacement(card: CGRect(x: x, y: y, width: body.width + length, height: body.height))
      let along = min(max(a.midY - y, 0), body.height)
      if hasTip {
        placement.side = trailing ? .leading : .trailing
        placement.tip = tipAt(a.midY - y, along: body.height)
      }
      placement.home = CGPoint(x: trailing ? 0 : 1, y: along / body.height)
    }
    return placement
  }

  /// The place for a card with a line: over the page, `apart` from the sidebar's
  /// edge and from the ring, its title level with the control when it can be.
  static func apart(body: CGSize, anchor a: CGRect, radius: CGFloat, bounds b: CGRect, page: CGRect, prefers: Preference,
                    line hasLine: Bool, enter: CGFloat, meet: CGFloat? = nil, gap baseGap: CGFloat = HintCardMetrics.apart,
                    bendOut: CGFloat = HintCardMetrics.lineBend, extra: CGFloat = 0, drop: CGFloat = 0,
                    keepsToPage: Bool = true) -> HintPlacement {
    let m = HintCardMetrics.self
    var gap = baseGap + extra
    let vgap = m.apart + extra / 2
    let target = a.insetBy(dx: -m.ringOutset, dy: -m.ringOutset)
    let ringRadius = radius + m.ringOutset
    // The card keeps inside the page's card when that has the room.
    let area = page.insetBy(dx: 24, dy: 24).intersection(b)
    let onPage = keepsToPage && area.width >= body.width && area.height >= body.height
    let inside = onPage ? area : b
    // Beside it with a shorter bridge before above or below it (a window at its smallest).
    func sideFits(_ gap: CGFloat) -> Bool {
      max(target.maxX + gap, onPage ? page.minX + gap : b.minX) + body.width <= b.maxX || target.minX - gap - body.width >= b.minX
    }
    let shortBridge: CGFloat = 24
    if prefers != .vertical, gap > shortBridge, !sideFits(gap), sideFits(shortBridge) { gap = shortBridge }
    let trailingX = max(target.maxX + gap, onPage ? page.minX + gap : b.minX)
    let fitsTrailing = trailingX + body.width <= b.maxX
    let fitsLeading = target.minX - gap - body.width >= b.minX
    let fitsBelow = target.maxY + vgap + body.height <= b.maxY
    let fitsAbove = target.minY - vgap - body.height >= b.minY
    let vertical = prefers == .vertical ? fitsBelow || fitsAbove || !(fitsTrailing || fitsLeading) : !(fitsTrailing || fitsLeading)
    var placement: HintPlacement
    if vertical {
      let below = fitsBelow || !fitsAbove
      let x = max(min(target.midX - body.width / 2, inside.maxX - body.width), inside.minX)
      let y = min(max(below ? target.maxY + vgap : target.minY - vgap - body.height, inside.minY), max(inside.minY, inside.maxY - body.height))
      // Nearly under the control: the line leaves from right over it, on the flat part of the card's edge.
      var startX = x + body.width / 2
      if abs(startX - target.midX) < 2 * m.lineCorner {
        startX = min(max(target.midX, x + m.cornerRadius + 8), x + body.width - m.cornerRadius - 8)
      }
      placement = HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
      if hasLine {
        placement.line = HintLine(start: CGPoint(x: startX, y: below ? y : y + body.height),
                                  end: CGPoint(x: target.midX, y: below ? target.maxY : target.minY), horizontal: false)
      }
      placement.home = CGPoint(x: (startX - x) / body.width, y: below ? 0 : 1)
    } else {
      let trailing = fitsTrailing || !fitsLeading
      var x = trailing ? trailingX : target.minX - gap - body.width
      // A control past the page's right edge (Dew Agent's New chat, at the panel's far end): the card keeps over the page
      // when it has the room, clear of the panel's own controls, and its line runs on to the control (it sat over the
      // panel's Back and title).
      if !trailing, onPage, target.minX >= page.maxX - 4 { x = min(x, inside.maxX - body.width) }
      // Where the line meets the ring: on the flat part of its side.
      let flat = min(ringRadius, target.height / 2)
      let endY = min(max(meet ?? target.midY, target.minY + flat), target.maxY - flat)
      // The height the line goes across at: the ring's, or `meet` where the ring doesn't reach it.
      let across = meet.flatMap { abs($0 - endY) >= 1 ? $0 : nil }
      let y = max(min((across ?? endY) - enter + drop, inside.maxY - body.height), inside.minY)
      var startY = y + min(enter, body.height / 2)
      if let across {
        startY = min(max(across, y + m.cornerRadius + 8), y + body.height - m.cornerRadius - 8)
      } else if abs(startY - endY) < 2 * m.lineCorner {
        startY = min(max(endY, y + m.cornerRadius + 8), y + body.height - m.cornerRadius - 8)
      }
      placement = HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
      if hasLine {
        // A line that has to turn turns right beside the ring, and clear of the page's edge itself.
        let ringEdge = trailing ? target.maxX : target.minX
        let cardEdge = trailing ? x : x + body.width
        var bend = ringEdge + (trailing ? bendOut : -bendOut)
        for edge in [page.minX, page.maxX] where abs(bend - edge) < m.lineClear {
          let inside = edge + (trailing ? m.lineClear : -m.lineClear)
          if abs(inside - ringEdge) >= 2, abs(cardEdge - inside) >= 2, (inside - ringEdge) * (cardEdge - inside) > 0 { bend = inside }
        }
        placement.line = HintLine(start: CGPoint(x: cardEdge, y: startY), end: CGPoint(x: ringEdge, y: endY), horizontal: true, bend: bend)
      }
      placement.home = CGPoint(x: trailing ? 0 : 1, y: (startY - y) / body.height)
    }
    placement.target = target
    placement.targetRadius = ringRadius
    return placement
  }

  /// The walkthrough's last card: in the middle of the page (its payoff), inside `b`.
  static func centered(body: CGSize, bounds b: CGRect, page: CGRect) -> HintPlacement {
    let area = page.width >= body.width && page.height >= body.height ? page : b
    let x = max(min(area.midX - body.width / 2, b.maxX - body.width), b.minX)
    let y = max(min(area.midY - body.height / 2, b.maxY - body.height), b.minY)
    return HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
  }

  /// Ask Dew's card with AI off while Ask Dew lives in the sidebar's row (its default place): under
  /// the top bar at the page's near end, beside the row where its key comes once AI is on.
  static func underSidebarRow(body: CGSize, bounds b: CGRect, page: CGRect) -> HintPlacement {
    let area = page.width >= body.width ? page : b
    let x = max(min(area.minX + 16, b.maxX - body.width), b.minX)
    let y = max(min(area.minY + Metrics.topBarButtonHeight + 28, b.maxY - body.height), b.minY)
    return HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
  }

  /// Ask Dew's card with AI off: under the top bar's far end, where Dew Agent's button comes once AI is on.
  static func underTopBarEnd(body: CGSize, bounds b: CGRect, page: CGRect) -> HintPlacement {
    let area = page.width >= body.width ? page : b
    let x = max(min(area.maxX - 16 - body.width, b.maxX - body.width), b.minX)
    let y = max(min(area.minY + Metrics.topBarButtonHeight + 28, b.maxY - body.height), b.minY)
    return HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
  }

  /// Lazy Search's step done: in the middle of the page, just under the practice page's words (they end within its top
  /// 120 pt), where the box's results were and the eye is when the box closes.
  static func underPageWords(body: CGSize, bounds b: CGRect, page: CGRect) -> HintPlacement {
    let area = page.width >= body.width ? page : b
    let x = max(min(area.midX - body.width / 2, b.maxX - body.width), b.minX)
    // (The page's frame has the top bar over its words; their 120 pt start under it.)
    let y = max(min(page.minY + Metrics.topBarHeight + 128, b.maxY - body.height), b.minY)
    return HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
  }

  static func centeredLow(body: CGSize, bounds b: CGRect, page: CGRect) -> HintPlacement {
    let area = page.width >= body.width ? page : b
    let x = max(min(area.midX - body.width / 2, b.maxX - body.width), b.minX)
    let y = max(min(area.maxY - 56 - body.height, b.maxY - body.height), b.minY)
    return HintPlacement(card: CGRect(x: x, y: y, width: body.width, height: body.height))
  }
}

/// The card's outline (`HintCardShape`): a continuous rounded rectangle with a soft tip merged into the edge facing the
/// control, or that edge's corner squared off into a tail. With no tip, the rounded rectangle alone. Top-left
/// coordinates.
struct HintCardShape: Equatable {
  var side: HintCardSide?
  var tip: HintCardTip?

  /// The card's body inside `rect`: what's left without the tip's length.
  static func body(in rect: CGRect, side: HintCardSide?) -> CGRect {
    let t = HintCardMetrics.tipLength
    switch side {
    case .top: return CGRect(x: rect.minX, y: rect.minY + t, width: rect.width, height: rect.height - t)
    case .bottom: return CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - t)
    case .leading: return CGRect(x: rect.minX + t, y: rect.minY, width: rect.width - t, height: rect.height)
    case .trailing: return CGRect(x: rect.minX, y: rect.minY, width: rect.width - t, height: rect.height)
    case nil: return rect
    }
  }

  func path(in rect: CGRect) -> CGPath {
    let m = HintCardMetrics.self
    let body = Shapes.continuousAsSwiftUI(Self.body(in: rect, side: side), radius: m.cornerRadius)
    guard let side, let tip else { return body }
    let along = side == .top || side == .bottom ? rect.width : rect.height
    // Drawn as if the tip were on top (`u` along the edge, `v` down from the point), then mapped onto `side`.
    func p(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
      switch side {
      case .top: CGPoint(x: rect.minX + u, y: rect.minY + v)
      case .bottom: CGPoint(x: rect.minX + u, y: rect.maxY - v)
      case .leading: CGPoint(x: rect.minX + v, y: rect.minY + u)
      case .trailing: CGPoint(x: rect.maxX - v, y: rect.minY + u)
      }
    }
    let t = m.tipLength
    // The tip reaches 2 pt into the body so the two merge without a seam.
    let extra = CGMutablePath()
    switch tip {
    case .centered(let c):
      let hw = m.tipHalfWidth
      extra.move(to: p(c - hw, t + 2))
      extra.addLine(to: p(c - hw, t))
      extra.addCurve(to: p(c, 0), control1: p(c - hw * 0.5, t), control2: p(c - hw * 0.35, 0))
      extra.addCurve(to: p(c + hw, t), control1: p(c + hw * 0.35, 0), control2: p(c + hw * 0.5, t))
      extra.addLine(to: p(c + hw, t + 2))
    case .corner(let atEnd):
      // Squares the corner off (past where it starts to bend) and runs the side edge straight up to the point.
      let u = { (x: CGFloat) in atEnd ? along - x : x }
      let tail = m.tailLength, square = m.cornerRadius * 2
      extra.move(to: p(u(tail), t))
      extra.addCurve(to: p(u(0), 0), control1: p(u(tail * 0.45), t), control2: p(u(1.5), t * 0.4))
      extra.addLine(to: p(u(0), t + square))
      extra.addLine(to: p(u(tail), t + square))
    }
    extra.closeSubpath()
    return body.union(extra)
  }
}
