import AppKit
import DewCore
import Observation

/// Dew's own workspaces' tile icons, drawn like the All workspaces box, with `CGPath`s (the E2E suite names
/// `SpecialWorkspaceGlyph` and `SpecialWorkspaceGlyphChoice`). The ids name the drawn options:
/// Quick is E6, Agents E10; E3 (External links', merged into Junk drawer), D4 for Quick and B9, B10, D12 and B12 for
/// Agents are kept as backups to switch to. Drawn by `SpringGlyph`.
enum SpecialWorkspaceGlyph: String, CaseIterable, Sendable {
  /// External links' (merged into Junk drawer): a link flies into an open window and turns into a page there.
  case e3 = "E3"
  /// Quick: a magnifier sweeps over a pad of sticky notes; the top note flutters.
  case e6 = "E6"
  /// Quick: a magnifier sweeps over a folder of dashes and a stray page hops out.
  case d4 = "D4"
  /// Agents: a bot with ears and a smile; the ears wiggle as the antenna boings.
  case b9 = "B9"
  /// Agents: a bot whose round eyes turn into happy arcs as its head tilts.
  case b10 = "B10"
  /// Agents: a droid with a visor; a bar of light sweeps across it.
  case d12 = "D12"
  /// Agents: a little house whose roof lifts; a bot pops up out of it and waves.
  case b12 = "B12"
  /// Agents: threads woven over and under; on hover the arch lifts and the wave rolls.
  case e10 = "E10"
  // Settings' own drawn icons, in the same style (SettingsGlyphs.swift): the Tweaks page's, and the auto-sync tiles'
  // (Settings › Account and the sync window).
  /// Tweaks: a page and a marker; the marker swipes a line across it.
  case tweaks = "settings-tweaks"
  /// Workspaces & Pages: pages in a box; they pop up out of it.
  case syncPages = "sync-pages"
  /// Cookies: a cookie with a bite; it tilts and crumbs hop out.
  case syncCookie = "sync-cookies"
  /// Incognito: a hat over glasses; the hat tips.
  case syncIncognito = "sync-incognito"

  var design: SpringGlyphDesign {
    switch self {
    case .e3: Self.linkBecomesPage
    case .e6: Self.lensOverPad
    case .d4: Self.escapingPage
    case .b9: Self.botWithEars
    case .b10: Self.happyBot
    case .d12: Self.scannerVisor
    case .b12: Self.wavingBot
    case .e10: Self.hillWeave
    case .tweaks: Self.markerPage
    case .syncPages: Self.boxOfPages
    case .syncCookie: Self.bittenCookie
    case .syncIncognito: Self.hatAndGlasses
    }
  }

  /// The glyph a workspace's tile draws, if it is one of Dew's own.
  @MainActor static func glyph(for workspace: Workspace) -> SpecialWorkspaceGlyph? {
    if workspace.isQuick { return SpecialWorkspaceGlyphChoice.shared.quick }
    if workspace.isAgents { return SpecialWorkspaceGlyphChoice.shared.agents }
    return nil
  }

  /// How lit a special workspace's glyph is: Agents in the accent while a chat works or waits
  /// on the person (under its ✋); Junk drawer holding pages at full strength (primary); empty Junk drawer and idle Agents
  /// in the quiet color (secondary), which their tile grays further.
  @MainActor static func ink(for workspace: Workspace, accent: @autoclosure () -> NSColor) -> NSColor {
    let idle = workspace.isGrayedOut && !workspace.agentsNeedYou
    return workspace.isAgents && !idle ? accent() : idle ? .secondaryLabelColor : .labelColor
  }
}

/// Which glyph Quick and Agents show: the picked one first, then its backups. A backup is switched to with the defaults
/// `DewQuickGlyph` and `DewAgentsGlyph` (`defaults write com.dewbrowser.macos DewAgentsGlyph B10`, or the launch
/// argument `-DewAgentsGlyph B10`); the E2E captures switch them in place, and the tiles, reading it in their
/// observation, draw the new one.
@MainActor @Observable final class SpecialWorkspaceGlyphChoice {
  static let shared = SpecialWorkspaceGlyphChoice()
  /// The picked glyph, then its backups.
  static let quickGlyphs: [SpecialWorkspaceGlyph] = [.e6, .d4]
  static let agentsGlyphs: [SpecialWorkspaceGlyph] = [.e10, .b9, .b10, .d12, .b12]

  var quick: SpecialWorkspaceGlyph
  var agents: SpecialWorkspaceGlyph

  init(defaults: UserDefaults = .standard) {
    func pick(_ key: String, _ list: [SpecialWorkspaceGlyph]) -> SpecialWorkspaceGlyph {
      defaults.string(forKey: key).flatMap(SpecialWorkspaceGlyph.init(rawValue:)).flatMap { list.contains($0) ? $0 : nil } ?? list[0]
    }
    quick = pick("DewQuickGlyph", Self.quickGlyphs)
    agents = pick("DewAgentsGlyph", Self.agentsGlyphs)
  }
}

private typealias S = GlyphShape
private typealias M = SpringGlyphMotion
private typealias Part = SpringGlyphPart

private func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
private func both(_ s: CGFloat) -> CGSize { CGSize(width: s, height: s) }

// The designed glyphs, number for number.
extension SpecialWorkspaceGlyph {
  /// A chain link of two rings on the diagonal, drawn about (0, 0), placed at (`x`, `y`) and scaled by `k`.
  private static func linkRings(at x: CGFloat, _ y: CGFloat, scale k: CGFloat) -> [(body: CGPath, hole: CGPath)] {
    let place = CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: x, y: y))
    let ends: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(-2.5, 2.5, -0.7, 0.7), (0.7, -0.7, 2.5, -2.5)]
    return ends.map { e in (S.applying(S.capsule(e.0, e.1, e.2, e.3, 4.8), place), S.applying(S.capsule(e.0, e.1, e.2, e.3, 1.6), place)) }
  }

  /// An open window: a frame with a title bar and its three dots; its page area is empty, so what lands there has room.
  private static func openWindow(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> (body: CGPath, holes: [CGPath]) {
    (S.rect(x, y, w, h, 3.2),
     [S.rect(x + 1.5, y + 4.2, w - 3, h - 5.7, 1.8), S.circle(x + 2.9, y + 2.1, 0.7), S.circle(x + 4.9, y + 2.1, 0.7), S.circle(x + 6.9, y + 2.1, 0.7)])
  }

  /// E3 · Link becomes a page: the link flies into the open window and turns into a page there.
  static var linkBecomesPage: SpringGlyphDesign {
    let window = openWindow(2, 6.2, 17.6, 15)
    let rings = linkRings(at: 19.4, 3.4, scale: 0.62)
    return SpringGlyphDesign(parts: [
      Part("window", [window.body], holes: window.holes, motion: M(dy: 0.9), delay: 0.3, duration: 0.3, bounce: 0.55),
      Part("page", [S.rect(6.4, 12.4, 8.8, 6.6, 1.2)], holes: [S.capsule(8.2, 14.4, 13.4, 14.4, 1.2), S.capsule(8.2, 16.7, 11.4, 16.7, 1.2)],
           motion: M(pivot: pt(10.8, 15.7), restScale: both(0.3)), delay: 0.34, duration: 0.36, bounce: 0.45, fade: .appear),
      Part("flight", [], motion: M(dx: -8.6, dy: 12.2, degrees: -200, pivot: pt(19.4, 3.4)), duration: 0.46, bounce: 0),
      Part("linkA", [rings[0].body], holes: [rings[0].hole], fade: .tail, parent: "flight"),
      Part("linkB", [rings[1].body], holes: [rings[1].hole], fade: .tail, parent: "flight"),
    ])
  }

  private static var sticky: CGPath { S.polygon([pt(5.6, 6.4), pt(17.2, 6.4), pt(17.2, 13.6), pt(12.4, 18.4), pt(5.6, 18.4)]) }
  private static var curl: CGPath {
    let p = CGMutablePath()
    p.move(to: pt(17.2, 13.6))
    p.addLine(to: pt(12.4, 18.4))
    p.addLine(to: pt(12.4, 14.8))
    p.addQuadCurve(to: pt(13.6, 13.6), control: pt(12.4, 13.6))
    p.closeSubpath()
    return p
  }

  /// E6 · Lens over the pad: a magnifier sweeps over a pad of sticky notes and the top note flutters.
  static var lensOverPad: SpringGlyphDesign {
    SpringGlyphDesign(parts: [
      Part("back", [S.centered(12.6, 10.6, 11.6, 11.6, 2.2, rotated: 8)]),
      Part("front", [sticky], holes: [S.capsule(8, 9.6, 14.4, 9.6, 1.3), S.capsule(8, 12.4, 12.4, 12.4, 1.3)], round: 1.6,
           motion: M(dy: -1.2, degrees: -8, pivot: pt(5.6, 6.4)), delay: 0.1, bounce: 0.5),
      Part("curl", [curl], round: 0.8, motion: M(pivot: pt(12.4, 13.6), scale: both(1.3)), delay: 0.16, parent: "front"),
      Part("lens", [S.circle(16.2, 16.2, 3.8), S.capsule(18.9, 18.9, 21.2, 21.2, 2.1)], holes: [S.circle(16.2, 16.2, 2.2)],
           motion: M(dx: -4, dy: -4.4, degrees: -12, pivot: pt(16.2, 16.2)), duration: 0.46, bounce: 0.4),
    ])
  }

  /// D4 · Escaping page: a magnifier sweeps in and a stray page hops out of a folder that's only dashes.
  static var escapingPage: SpringGlyphDesign {
    let ends: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(3.4, 5, 6.4, 5), (9.4, 7, 11.6, 7), (14.6, 7, 17.4, 7), (3.4, 8.6, 3.4, 11.2),
                                                         (3.4, 14.2, 3.4, 16.4), (6.4, 17.6, 8.6, 17.6), (17.4, 9.8, 17.4, 11.2)]
    let dashes = ends.map { e in S.capsule(e.0, e.1, e.2, e.3, 1.4) }
    return SpringGlyphDesign(parts: [
      Part("folder", dashes),
      Part("page", [S.centered(9.6, 11.2, 6.2, 7.6, 1.3)], holes: [S.capsule(8, 10.2, 11.2, 10.2, 1.2)],
           motion: M(dx: -1.6, dy: -4.4, degrees: -16, pivot: pt(9.6, 11.2)), delay: 0.14, duration: 0.44, bounce: 0.45),
      Part("lens", [S.circle(14.6, 15, 4.3), S.capsule(17.6, 18, 20.4, 20.8, 2.2)], holes: [S.circle(14.6, 15, 2.6)],
           motion: M(dx: -2.4, dy: -2, degrees: -10, pivot: pt(14.6, 15)), duration: 0.46, bounce: 0.4),
    ])
  }

  private static var antenna: [CGPath] { [S.capsule(12, 7.4, 12, 4.8, 1.4), S.circle(12, 3.6, 1.7)] }

  /// B9 · Bot with ears: ears and a smile; the ears wiggle up as the antenna boings.
  static var botWithEars: SpringGlyphDesign {
    SpringGlyphDesign(offsetY: 0.4, parts: [
      Part("head", [S.rect(5.4, 8, 13.2, 11.6, 4)], motion: M(degrees: -8, pivot: pt(12, 19.6)), duration: 0.42, bounce: 0.35),
      Part("earL", [S.rect(2.6, 11.4, 2.2, 4.6, 1.1)], motion: M(dy: -1, degrees: -14, pivot: pt(3.7, 15.8)), delay: 0.1, bounce: 0.6, parent: "head"),
      Part("earR", [S.rect(19.2, 11.4, 2.2, 4.6, 1.1)], motion: M(dy: -1, degrees: 14, pivot: pt(20.3, 15.8)), delay: 0.14, bounce: 0.6, parent: "head"),
      Part("eyes", [S.centered(9.5, 12.8, 2.2, 3, 1.1), S.centered(14.5, 12.8, 2.2, 3, 1.1)], cut: true,
           motion: M(pivot: pt(12, 13.2), scale: CGSize(width: 1, height: 0.4)), delay: 0.1, duration: 0.3, parent: "head"),
      Part("mouth", [S.capsule(10.8, 16.2, 13.2, 16.2, 1.1)], cut: true, motion: M(pivot: pt(12, 16.2), scale: CGSize(width: 1.45, height: 1)),
           delay: 0.12, parent: "head"),
      Part("antenna", antenna, motion: M(degrees: 22, pivot: pt(12, 7.6)), delay: 0.06, duration: 0.55, bounce: 0.6, parent: "head"),
    ])
  }

  /// B10 · Happy bot: the round eyes turn into happy arcs as the head tilts.
  static var happyBot: SpringGlyphDesign {
    SpringGlyphDesign(offsetY: 0.4, parts: [
      Part("head", [S.rect(4.8, 8, 14.4, 11.6, 4.2)], motion: M(degrees: -8, pivot: pt(12, 19.6)), duration: 0.42, bounce: 0.35),
      Part("eyes", [S.circle(9.2, 13.6, 1.45), S.circle(14.8, 13.6, 1.45)], cut: true, delay: 0.08, fade: .shutHalf, parent: "head"),
      Part("happy", [S.band(9.2, 14.4, 1.5, 1.2, from: 200, to: 340), S.band(14.8, 14.4, 1.5, 1.2, from: 200, to: 340)], cut: true,
           delay: 0.08, fade: .openHalf, parent: "head"),
      Part("antenna", antenna, motion: M(degrees: 22, pivot: pt(12, 7.6)), delay: 0.06, duration: 0.55, bounce: 0.6, parent: "head"),
    ])
  }

  /// D12 · Scanner visor: a droid with a visor and no antenna; a bar of light sweeps across it as it tilts.
  static var scannerVisor: SpringGlyphDesign {
    SpringGlyphDesign(offsetY: 0.4, parts: [
      Part("head", [S.rect(4.4, 4.6, 15.2, 14.2, 6.4), S.rect(7.6, 19.6, 8.8, 1.8, 0.9)], motion: M(degrees: -6, pivot: pt(12, 20.4)),
           duration: 0.42, bounce: 0.4),
      Part("visor", [S.rect(6.6, 9.2, 10.8, 5.2, 2.6)], cut: true, parent: "head"),
      Part("bar", [S.capsule(8.8, 11.8, 11, 11.8, 1.8)], motion: M(dx: 4.2), delay: 0.06, duration: 0.5, bounce: 0.45, parent: "head"),
    ])
  }

  /// B12 · Waving bot: the roof lifts, a bot pops up out of the house and waves.
  static var wavingBot: SpringGlyphDesign {
    let roof = CGMutablePath()
    roof.addLines(between: [pt(4.4, 11.8), pt(12, 5.2), pt(19.6, 11.8)])
    roof.closeSubpath()
    return SpringGlyphDesign(offsetY: 0.4, parts: [
      // Lifted less than the mock's 3.4 pt: tipped 16°, its peak would leave the square.
      Part("roof", [roof], round: 1.4, motion: M(dy: -2, degrees: -16, pivot: pt(5, 12)), duration: 0.42),
      Part("bot", [S.rect(8.4, 12.6, 7.2, 6, 2.2), S.capsule(12, 12.6, 12, 10.8, 1.1), S.circle(12, 10.2, 1.2)], motion: M(dy: -5.6),
           delay: 0.1, duration: 0.42, bounce: 0.45),
      Part("arm", [S.capsule(15.4, 15.6, 18.2, 13.4, 1.4)], motion: M(degrees: -46, pivot: pt(15.4, 15.6)), delay: 0.26, duration: 0.6,
           bounce: 0.7, parent: "bot"),
      Part("eyes", [S.circle(10.6, 15, 0.8), S.circle(13.4, 15, 0.8)], cut: true, parent: "bot"),
      Part("house", [S.rect(5.2, 12.2, 13.6, 8.2, 2.4)], holes: [S.rect(10.3, 15.6, 3.4, 4.8, 1)]),
    ])
  }

  /// E10 · Hill weave: an arch behind, a wave and a dip woven through each other, all meeting at the ends; on hover
  /// the arch lifts, the dip deepens and the wave rolls.
  static var hillWeave: SpringGlyphDesign {
    func t(_ x: CGFloat) -> CGFloat { (x - 3.2) / 17.6 }
    func bell(_ x: CGFloat) -> CGFloat { pow(sin(.pi * min(1, max(0, t(x)))), 2) }
    let weave = SpringGlyphWeave(from: 3.2, to: 20.8, width: 2.3, strands: [
      { x, p in 13 - 8.2 * (1 + 0.12 * p) * bell(x + 0.6) },
      { x, p in 13 - 3 * sin(2 * .pi * t(x) + .pi * 0.6 * p) * sin(.pi * t(x)) },
      { x, p in 13 + 6.4 * (1 + 0.14 * p) * pow(bell(x - 1.2), 1.4) },
    ], depth: { i, x, _ in i == 0 ? -100 : i == 2 ? (x < 12 ? 1 : -1) : 0 })
    return SpringGlyphDesign(parts: [Part("weave", [], duration: 0.6, bounce: 0.3, weave: weave)])
  }
}
