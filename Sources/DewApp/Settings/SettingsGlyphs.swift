import AppKit
import DewCore

/// Settings' own drawn icons, drawn like the All workspaces box (`SpringGlyph`, design rule I6): the Tweaks page's icon
/// in the left list (still, as the SF Symbols beside it are) and the auto-sync tiles' (Workspaces & Pages, Cookies,
/// Incognito), which spring out while a tile is hovered.
extension AutoSyncOptions {
  /// An auto-sync tile's drawn glyph, nil for a tile that has none.
  var glyph: SpecialWorkspaceGlyph? {
    switch self {
    case .session: return .syncPages
    case .cookies: return .syncCookie
    default: return nil
    }
  }
}

private typealias S = GlyphShape
private typealias M = SpringGlyphMotion
private typealias Part = SpringGlyphPart

private func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

// Settings' glyphs, in the 24 pt square, y down.
extension SpecialWorkspaceGlyph {
  // Tweaks' glyph sits in Settings' page list among SF Symbols drawn as outlines, so it's an outline too (design rule
  // I4): each shape a ring 1.7 pt wide, cut 1 pt clear of what's behind it as every part is.

  /// A page outline (its frame, the paper inside cut out) and its lines, the lines a part of their own (a part's holes
  /// would cut them).
  private static func pageOutline(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> (body: CGPath, holes: [CGPath]) {
    (S.rect(x, y, w, h, 2.8), [S.rect(x + 1.7, y + 1.7, w - 3.4, h - 3.4, 1.4)])
  }

  /// Marker page: a page with a short mark on its middle line and a marker at its corner; the marker rises to the
  /// line's end as the mark grows across it.
  static var markerPage: SpringGlyphDesign {
    let page = pageOutline(3, 3, 14, 17.6)
    return SpringGlyphDesign(parts: [
      Part("page", [page.body], holes: page.holes),
      Part("lines", [S.capsule(6.4, 7.4, 12.8, 7.4, 1.6), S.capsule(6.4, 15.8, 10, 15.8, 1.6)]),
      Part("mark", [S.capsule(6.4, 11.6, 13.2, 11.6, 2.4)], motion: M(pivot: pt(5.2, 11.6), restScale: CGSize(width: 0.42, height: 1)),
           delay: 0.06, duration: 0.46, bounce: 0.2),
      Part("marker", [S.capsule(15.6, 18.4, 20.6, 13.4, 3.6), S.polygon([pt(13.4, 20.8), pt(14.2, 17.6), pt(16.6, 20)])],
           holes: [S.capsule(16.4, 17.6, 19.8, 14.2, 0.9)], round: 0.5, motion: M(dx: 0.8, dy: -8.4), duration: 0.46, bounce: 0.35),
    ])
  }

  /// A card of two lines, turned `degrees` about its middle.
  private static func card(_ x: CGFloat, _ y: CGFloat, _ degrees: CGFloat) -> (body: CGPath, holes: [CGPath]) {
    let center = pt(x + 3.8, y + 5.2)
    let lines = [S.capsule(x + 1.8, y + 2.4, x + 5.8, y + 2.4, 1.2), S.capsule(x + 1.8, y + 4.6, x + 4.6, y + 4.6, 1.2)]
    return (S.rect(x, y, 7.6, 10.4, 1.4, rotated: degrees), lines.map { S.rotated($0, degrees, about: center) })
  }

  /// Box of pages: two pages stand in a box (the All workspaces box's idea); they pop up out of it.
  static var boxOfPages: SpringGlyphDesign {
    let left = card(5, 4.6, -12), right = card(11.4, 3.6, 10)
    return SpringGlyphDesign(parts: [
      Part("left", [left.body], holes: left.holes, motion: M(dy: -2.6, degrees: -8, pivot: pt(8.8, 14)), delay: 0.04, bounce: 0.5),
      Part("right", [right.body], holes: right.holes, motion: M(dy: -3.2, degrees: 8, pivot: pt(15.2, 13.6)), delay: 0.1, bounce: 0.5),
      Part("box", [S.polygon([pt(3, 11.6), pt(21, 11.6), pt(19.6, 21), pt(4.4, 21)])], holes: [S.capsule(9.6, 14.8, 14.4, 14.8, 1.6)],
           round: 1.6, motion: M(dy: 0.6), duration: 0.3),
    ])
  }

  /// Bitten cookie: chips cut through it and a bite out of its corner; it tilts and two crumbs hop out of the bite.
  static var bittenCookie: SpringGlyphDesign {
    SpringGlyphDesign(parts: [
      Part("cookie", [S.circle(12, 12.6, 8.6)],
           holes: [S.circle(8.2, 10.4, 1.3), S.circle(11.6, 15.8, 1.2), S.circle(15.8, 13.6, 1.3), S.circle(7.8, 15.6, 0.9)],
           motion: M(degrees: -14, pivot: pt(12, 12.6)), duration: 0.45, bounce: 0.45),
      Part("bite", [S.circle(19.6, 5.6, 3.2), S.circle(16.6, 4.0, 2.4), S.circle(21.2, 8.8, 2.2)], cut: true, parent: "cookie"),
      Part("crumbs", [S.circle(18.6, 8.2, 0.9), S.circle(20.6, 11, 0.7)], motion: M(dx: 2.2, dy: -2.6), delay: 0.12, duration: 0.4,
           bounce: 0.4, fade: .appear),
    ])
  }

  /// Hat and glasses: Incognito's hat over a pair of glasses; the hat tips.
  static var hatAndGlasses: SpringGlyphDesign {
    let crown = S.polygon([pt(6.8, 10.2), pt(8.4, 3.6), pt(15.6, 3.6), pt(17.2, 10.2)])
    return SpringGlyphDesign(parts: [
      Part("glasses", [S.circle(8, 16.8, 3.4), S.circle(16, 16.8, 3.4), S.capsule(10.8, 16, 13.2, 16, 1.3)],
           holes: [S.circle(8, 16.8, 1.9), S.circle(16, 16.8, 1.9)]),
      Part("hat", [crown, S.capsule(3.4, 10.8, 20.6, 10.8, 2.2)], holes: [S.capsule(7.6, 8.2, 16.4, 8.2, 1.2)], round: 1.4,
           motion: M(dy: -2.4, degrees: -10, pivot: pt(4, 10.8)), duration: 0.42, bounce: 0.5),
    ])
  }
}
