import Foundation

/// The first-launch intro's every knob: the glass ripple plays over the desktop, at 6 s the name and "welcome home"
/// write themselves in white on the ripple's sheet, the card's own glass takes over as they glide into place, then the
/// sign-in builds (buttons, the app preview, the footer and the stoplights). Tuned in the setup mock (`IntroTiming` and
/// `Beat` there); the names are the mock's, so its JSON drops in as it is.
///
/// Two clocks: the ripple's (`tr`, seconds since the glass intro's first frame on screen) and the sign-in's (`t`, seconds
/// since `signStart` on the ripple's). The beats (`name` … `end`) are on the sign-in's; the glass, the band, the glow and
/// the ink on the ripple's.
///
/// To retune: paste the mock's final JSON over `chosen`. A name missing from it keeps its default here.
public struct IntroTiming: Sendable, Equatable {
  /// The picked timing (the mock's FINAL.json).
  public static let chosen = #"""
  {"signStart": 6.0, "name": 0.3, "wordDelay": 0.08, "wordDur": 0.4, "wordMask": 0, "type": 1.3, "perChar": 0.05, "charFade": 0.16, "linePause": 0.1, "spark": 2.2, "sparkStep": 0.05, "sparkDur": 0.14, "sparkFromScale": 0.5, "sparkBack": 0.9, "sparkOpacityDur": 0.06, "glassStart": 8.22, "glassDur": 0.85, "glassCurve": 2, "rippleFadeStart": -1, "glassSweep": 0.15, "glassSweepDark": 0.1, "sweepStart": 8.2, "sweepDur": 0.8, "sweepLinear": 1, "inkStartT": -1, "inkFrom": 0.12, "inkTo": 0.38, "sunGlow": 0.35, "sunGlowEnd": 9.12, "sunGlowDark": 0.08, "sunGlowEndDark": 8.92, "nameScale": 2.0, "nameY": 196, "move": 3.0, "moveDur": 0.85, "moveCurve": 1, "window": 3.8, "windowDur": 0.5, "windowOpacityDur": 0.3, "windowBlur": 4, "windowBlurDur": 0.28, "windowDx": 20, "windowScale": 0.98, "rail": 3.83, "applets": 3.83, "title": 3.83, "rowStart": 3.83, "rowStep": 0.025, "page": 3.9, "pageDur": 0.35, "pageBlur": 4, "buttons": 3.68, "buttonStep": 0.06, "buttonDur": 0.32, "buttonOpacityDur": 0.24, "footer": 3.92, "footerDur": 0.26, "lights": 3.7, "end": 6.6, "buttonBlur": 2, "buttonBlurDur": 0.2, "buttonRise": 6, "glassBlurLeadDark": 0.35, "nameX": 465, "inkWipeStart": 8.4, "inkWipeStagger": 0.018, "inkWipeDur": 0.06, "darkTintDur": 0.8, "sunGlowStart": 8.62, "inkWipeLineStep": 0.03, "darkTintCurve": 1, "inkWipeCurve": 1, "inkShadowOpacity": 0.28, "holdAt": 7.6, "welcome": 2.5, "nameByRing": 1, "sunGlowX": 0.06, "sunGlowY": -0.12, "dewType": 0.3, "dewPerChar": 0.09, "lift": 0.8, "liftDur": 0.6}
  """#

  public static let current: IntroTiming = {
    do { return try IntroTiming(json: chosen) } catch {
      assertionFailure("IntroTiming.chosen: \(error)")
      return IntroTiming()
    }
  }()

  // MARK: The ripple's clock

  /// When the sign-in's clock starts (the name).
  public var signStart = 6.0
  /// The card's own glass comes in over the ripple's sheet: when, for how long, and its curve (0 ease in-out cubic,
  /// 1 cubic-bezier(0.4, 0, 0.2, 1), 2 smoothstep: the ripple shader's own ease, so the card and the desktop's lift move
  /// as one).
  public var glassStart = 9.0
  public var glassDur = 0.6
  public var glassCurve = 0.0
  /// The card's glass condenses from the words outward (1) instead of fading in evenly (0).
  public var glassRadial = 0.0
  /// Dark: the frost arrives this much before the dark tint, so the desktop is frosted out before it darkens; the tint's
  /// own ramp from `glassStart` (0: with the glass) and its curve (0 ease-out, 1 smoothstep), passing through a smoky
  /// violet.
  public var glassBlurLeadDark = 0.0
  public var darkTintDur = 0.0
  public var darkTintCurve = 0.0
  /// The ripple's sheet: negative, it leaves as the card's glass arrives (1 − glass); else it fades from this time.
  public var rippleFadeStart = 11.4
  public var rippleFadeDur = 0.6
  /// The words' ink turns from white to the card's text color between these points of the glass's arrival, or (with
  /// `inkStartT` ≥ 0) at that ripple time over `inkDurT`.
  public var inkFrom = 0.0
  public var inkTo = 1.0
  public var inkStartT = -1.0
  public var inkDurT = 0.22
  /// Light: the ink turns glyph by glyph (`inkGlyphStart`) from this ripple time (negative: all at once, with the glass),
  /// each over `inkWipeDur`, `inkWipeStagger` apart in a line, the lines `inkWipeLineStep` apart (0: one run in writing
  /// order), on a curve (0 cubic-bezier(0.4, 0, 0.2, 1), 1 ease in-out cubic). Dark keeps one white ink.
  public var inkWipeStart = -1.0
  public var inkWipeStagger = 0.012
  public var inkWipeDur = 0.09
  public var inkWipeLineStep = 0.0
  public var inkWipeCurve = 0.0
  /// The white type's soft shadow on the ripple's glass (black at this opacity, at full strength).
  public var inkShadowOpacity = 0.2
  /// One band of light across the card's glass as it arrives: its strength (0: none; dark's, negative: as light), when
  /// (negative: with the glass), how long, and its travel (0 ease in-out, 1 linear).
  public var glassSweep = 0.0
  public var glassSweepDark = -1.0
  public var sweepStart = -1.0
  public var sweepDur = 0.72
  public var sweepLinear = 0.0
  /// A warm glow kept low in the card as the ripple's sheet leaves (the sunrise's light): its peak, when it starts to
  /// fade (negative: as the glass settles) and when it's gone; dark's own (negative: as light).
  public var sunGlow = 0.0
  public var sunGlowStart = -1.0
  public var sunGlowEnd = 9.55
  public var sunGlowDark = -1.0
  public var sunGlowEndDark = -1.0
  /// Where that glow is centered, in the card's size (0,0 its top left): low in the middle for the sunrise, the top left
  /// for the window's light.
  public var sunGlowX = 0.5
  public var sunGlowY = 1.15

  /// The welcome waits here: the light stays on the wall, the glass gold, the name and "welcome home"
  /// finish writing and a Get started button comes in; the rest (the light fading, the card's glass, the glide and the
  /// build) plays from here only once it's pressed (`FirstLaunchIntroClock.resume`). Negative: no wait.
  public var holdAt = -1.0

  // MARK: The sign-in's clock

  /// The mark and the name come in where the ring wiping the glass's dew has passed, instead of spinning and wiping in
  /// on their own (`name`…`wordMask`).
  public var nameByRing = 0.0
  /// The mark alone at the glass's middle, where the drop lands: the ring wiping the dew shows it, then
  /// "Dew" types in beside it a letter at a time from `dewType` (`dewPerChar` apart, each over `charFade`; the pair stays
  /// centered as it grows), and from `lift` the pair rises over `liftDur` to its place above the line, which types in
  /// after it (`type`). Negative `dewType`: the mark and the name come in together where the line's left edge is.
  public var dewType = -1.0
  public var dewPerChar = 0.09
  public var lift = 0.8
  public var liftDur = 0.6
  /// The mark spins in, then the name: its delay after the mark, how long, and a wipe (1) or a blur-and-fade (0).
  public var name = 0.5
  public var wordDelay = 0.3
  public var wordDur = 0.55
  public var wordMask = 1.0
  /// "welcome home" types in, a letter at a time, each fading in over `charFade`.
  public var type = 1.35
  public var perChar = 0.065
  public var linePause = 0.12
  public var charFade = 0.1
  /// The three strokes pop: when, their stagger, how long, from what scale, the overshoot (easeOutBack's s), and how fast
  /// they become opaque (0: with the scale).
  public var spark = 2.3
  public var sparkStep = 0.07
  public var sparkDur = 0.4
  public var sparkFromScale = 0.0
  public var sparkBack = 2.6
  public var sparkOpacityDur = 0.0
  /// The name and the line on the ripple's glass: their size (1 = their place on the card) and centers (card points; the
  /// line's x is the card's middle; the name's is worked out from the line's width so the mark and "welcome" share a
  /// left edge, `nameX` only until the line is laid out).
  public var nameScale = 1.7
  public var titleScale = 1.12
  public var nameX = 470.0
  public var nameY = 186.0
  public var titleY = 312.0
  /// They glide to their places: when, how long, and the curve (0 ease in-out cubic, 1 cubic-bezier(0.35, 0, 0.25, 1)).
  public var move = 2.7
  public var moveDur = 0.85
  public var moveCurve = 0.0
  /// The sign-in buttons rise, one after another: when, the stagger, how long, the opacity's own clock (0: with the
  /// rise), the blur and its clock (0: the whole rise), and the rise. Filled controls never blur.
  public var buttons = 3.2
  public var buttonStep = 0.08
  public var buttonDur = 0.45
  public var buttonOpacityDur = 0.0
  public var buttonBlur = 4.0
  public var buttonBlurDur = 0.0
  public var buttonRise = 10.0
  /// The footer's fade, and the window's stoplights (negative: with the buttons).
  public var footer = 3.9
  public var footerDur = 0.6
  public var lights = -1.0
  /// The app preview comes in from the right, as glass: when, how long, and (with `windowOpacityDur` > 0) its opacity's
  /// clock, blur and its clock, slide and starting scale.
  public var window = 3.3
  public var windowDur = 0.7
  public var windowOpacityDur = 0.0
  public var windowBlur = 8.0
  public var windowBlurDur = 0.0
  public var windowDx = 40.0
  public var windowScale = 0.96
  /// Its workspaces and favorites pop, its title and rows cascade in, and the page lands last.
  public var rail = 3.7
  public var favorites = 3.75
  public var title = 3.95
  public var rowStart = 4.01
  public var rowStep = 0.04
  public var page = 4.25
  public var pageDur = 0.65
  public var pageBlur = 10.0
  /// The welcome's Get started button comes in (on the writing's clock, as the words: `IntroFrame.writeTime`), for
  /// how long, and how fast it goes once pressed.
  public var welcome = 2.95
  public var welcomeDur = 0.5
  public var welcomeOut = 0.25
  /// The mock's last frame.
  public var end = 6.75

  public init() {}

  public struct UnknownName: Error, Equatable {
    public let name: String
  }

  /// The defaults with `json`'s values (an object of name → number) over them. A name this table doesn't have throws.
  public init(json: String) throws {
    self.init()
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    guard let values = object as? [String: NSNumber] else { throw UnknownName(name: "(not an object of numbers)") }
    let fields = Self.fields
    for (name, value) in values {
      guard let field = fields[name] else { throw UnknownName(name: name) }
      self[keyPath: field] = value.doubleValue
    }
  }

  /// Every knob by its name in the mock's JSON.
  public static var fields: [String: WritableKeyPath<IntroTiming, Double>] {
    [
      "signStart": \.signStart, "glassStart": \.glassStart, "glassDur": \.glassDur,
      "glassCurve": \.glassCurve, "glassRadial": \.glassRadial, "glassBlurLeadDark": \.glassBlurLeadDark,
      "darkTintDur": \.darkTintDur, "darkTintCurve": \.darkTintCurve, "inkWipeStart": \.inkWipeStart,
      "inkWipeStagger": \.inkWipeStagger, "inkWipeDur": \.inkWipeDur, "inkWipeLineStep": \.inkWipeLineStep,
      "inkWipeCurve": \.inkWipeCurve, "inkShadowOpacity": \.inkShadowOpacity, "sunGlowStart": \.sunGlowStart,
      "rippleFadeStart": \.rippleFadeStart, "rippleFadeDur": \.rippleFadeDur, "inkFrom": \.inkFrom, "inkTo": \.inkTo,
      "inkStartT": \.inkStartT, "inkDurT": \.inkDurT, "glassSweep": \.glassSweep, "glassSweepDark": \.glassSweepDark,
      "sweepStart": \.sweepStart, "sweepDur": \.sweepDur, "sweepLinear": \.sweepLinear, "sunGlow": \.sunGlow,
      "sunGlowEnd": \.sunGlowEnd, "sunGlowDark": \.sunGlowDark, "sunGlowEndDark": \.sunGlowEndDark,
      "name": \.name, "wordDelay": \.wordDelay, "wordDur": \.wordDur, "wordMask": \.wordMask, "type": \.type,
      "perChar": \.perChar, "linePause": \.linePause, "charFade": \.charFade, "spark": \.spark,
      "sparkStep": \.sparkStep, "sparkDur": \.sparkDur, "sparkFromScale": \.sparkFromScale, "sparkBack": \.sparkBack,
      "sparkOpacityDur": \.sparkOpacityDur, "nameScale": \.nameScale, "titleScale": \.titleScale, "nameX": \.nameX, "nameY": \.nameY,
      "titleY": \.titleY, "move": \.move, "moveDur": \.moveDur, "moveCurve": \.moveCurve, "buttons": \.buttons,
      "buttonStep": \.buttonStep, "buttonDur": \.buttonDur, "buttonOpacityDur": \.buttonOpacityDur,
      "buttonBlur": \.buttonBlur, "buttonBlurDur": \.buttonBlurDur, "buttonRise": \.buttonRise, "footer": \.footer,
      "footerDur": \.footerDur, "lights": \.lights, "window": \.window, "windowDur": \.windowDur,
      "windowOpacityDur": \.windowOpacityDur, "windowBlur": \.windowBlur, "windowBlurDur": \.windowBlurDur,
      "windowDx": \.windowDx, "windowScale": \.windowScale, "rail": \.rail, "applets": \.favorites, "title": \.title,
      "rowStart": \.rowStart, "rowStep": \.rowStep, "page": \.page, "pageDur": \.pageDur, "pageBlur": \.pageBlur,
      "end": \.end, "holdAt": \.holdAt, "nameByRing": \.nameByRing, "sunGlowX": \.sunGlowX, "sunGlowY": \.sunGlowY, "welcome": \.welcome, "welcomeDur": \.welcomeDur, "welcomeOut": \.welcomeOut,
      "dewType": \.dewType, "dewPerChar": \.dewPerChar, "lift": \.lift, "liftDur": \.liftDur,
    ]
  }
}
