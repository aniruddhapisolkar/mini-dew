import AppKit
import DewCore

/// Where an agent's parts on a page go and how big their text is (`AgentPageOverlay`, `AgentPointOverlay`): no views, so
/// the app places its own the same way.

enum AgentEdgeLabel {
  /// The dense label's height (`PageMarkerEdge`).
  static let height: CGFloat = PageMarkerEdge.height
  /// The least frame above the card for the label to sit on its edge.
  static let leastMargin: CGFloat = PageMarkerEdge.leastMargin

  /// The label's top (window y) (`PageMarkerEdge`).
  static func top(of card: CGRect) -> CGFloat { PageMarkerEdge.top(of: card) }
  /// The dot and Stop alone.
  static let compactWidth: CGFloat = 62
  /// Paused: the sign, Resume agent and Stop.
  static let pausedCompactWidth: CGFloat = 150
  /// E2E diagnostics: what `room` was last given, per page.
  @MainActor static var lastCheck: [UUID: String] = [:]

  /// The part of the card's top edge (window x) the label may use, or nil: no title row (`band` 0) or no frame above the
  /// card. The title row's empty part when it has room for the dot and Stop, else the edge's left end.
  @MainActor static func room(for tabID: UUID, card: CGRect, band: CGFloat) -> ClosedRange<CGFloat>? {
    // The page's pause and title gap are read only past the guard, as before the split: in an observation each read
    // is a dependency, and the title gap moves with the title.
    if UIAnchors.underE2E { lastCheck[tabID] = "card \(card) band \(band) gap \(String(describing: AgentPresence.shared.titleGaps[tabID]))" }
    guard band > 0, card.minY >= leastMargin else { return nil }
    return room(for: tabID, card: card, band: band, paused: AgentPresence.shared.pauses[tabID] != nil,
                titleGap: AgentPresence.shared.titleGaps[tabID])
  }

  /// `room(for:card:band:)` from the page's pause and title gap as read already (the app reads them in its
  /// observations, not in a layout pass).
  @MainActor static func room(for tabID: UUID, card: CGRect, band: CGFloat, paused: Bool,
                              titleGap: ClosedRange<CGFloat>?) -> ClosedRange<CGFloat>? {
    if UIAnchors.underE2E { lastCheck[tabID] = "card \(card) band \(band) gap \(String(describing: titleGap))" }
    guard band > 0, card.minY >= leastMargin else { return nil }
    let least = paused ? pausedCompactWidth : compactWidth
    if let gap = titleGap {
      let lower = max(gap.lowerBound, card.minX + 8) + 4
      let upper = min(gap.upperBound, card.maxX) - 10
      if upper - lower >= least { return lower...upper }
    }
    // Up to where the title starts, clear of it.
    let lower = card.minX + 12
    let edgeEnd = min(card.maxX - 12, lower + leftEndWidth)
    let upper = (titleGap?.upperBound).map { min(card.maxX - 12, $0 - 6) } ?? edgeEnd
    if upper - lower >= compactWidth { return lower...upper }
    // No room clear of the title (a narrow card, the split screen's side card): still on the edge, whole, over the row's
    // left end, its controls and the title's start. It
    // sits across the edge, above the title's text.
    guard edgeEnd - lower >= compactWidth else { return nil }
    return lower...edgeEnd
  }

  /// How much of the edge's left end the label may take when the title row has no room and its title isn't measured.
  static let leftEndWidth: CGFloat = 220
}

/// Where a question's banner goes when it marks a place on the page (`ask-human --point`): off
/// a corner of the box like an arrow's note (`AgentPointingLayout.note`, `far`), `width` wide, so the question and the
/// place are one look apart, the arrow between (`AgentPointOverlay`). `nil` (the page's top) while it marks nothing, its
/// size isn't known yet, or the place is out of view.
@MainActor
enum AgentQuestionPlace {
  static let width: CGFloat = 320

  static func frame(_ question: AgentPresence.Question, tab: UUID, banner: CGSize, contentFrame: CGRect) -> CGRect? {
    // The pointings are read only once the banner and content have a size, as before the split (a body's dependency).
    guard banner.width > 0, contentFrame.width > 0 else { return nil }
    return frame(pointing: pointing(on: tab), banner: banner, contentFrame: contentFrame)
  }

  /// What the question marks on the page: its pointing, once the page has said where it is.
  static func pointing(on tab: UUID) -> AgentPresence.PointingBook.Entry? {
    AgentPresence.shared.pointings(on: tab).first(where: { $0.item.fromQuestion && !$0.item.pending })
  }

  /// `frame(_:tab:banner:contentFrame:)` from the pointing as read already (`pointing(on:)`; the app reads it in
  /// its observation, not in a layout pass).
  static func frame(pointing entry: AgentPresence.PointingBook.Entry?, banner: CGSize, contentFrame: CGRect) -> CGRect? {
    guard banner.width > 0, contentFrame.width > 0, let entry, let rect = entry.item.rect else { return nil }
    let view = contentFrame.size
    let box = AgentPointingLayout.box(AgentCursorGeometry.viewRect(rect, facts: entry.item.facts, viewWidth: view.width))
    guard AgentPointingLayout.offView(box, view: view) == nil else { return nil }
    let size = CGSize(width: width, height: banner.height)
    return AgentPointingLayout.note(size: size, box: box, view: view, far: true)
      .offsetBy(dx: contentFrame.minX, dy: contentFrame.minY)
  }
}

/// Text measured as the views draw it, so a part is placed before it's drawn.
enum AgentPointingText {
  static func width(_ text: String, _ font: NSFont) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font]).width)
  }

  static func height(_ text: String, _ font: NSFont, width: CGFloat, lines: Int) -> CGFloat {
    let rect = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
    let line = ceil(font.ascender - font.descender + font.leading)
    return min(ceil(rect.height), line * CGFloat(lines))
  }
}
