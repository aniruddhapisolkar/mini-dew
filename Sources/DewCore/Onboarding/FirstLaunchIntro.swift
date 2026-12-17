import AppKit
import Foundation

/// The sign-in card's first-launch intro (`IntroTiming`): when it plays, its clock, and where
/// every part of the card is at a moment of it. The app draws it (`SignInIntro` on the glass intro, the card's views);
/// the math is here so it's tested.
public enum FirstLaunchIntro {
  /// How the signed-out window first shows.
  public enum Mode: Equatable, Sendable {
    /// The glass ripple over the desktop, then the card building on it.
    case ripple
    /// Reduce Motion (or no GPU for the glass): the card fades in.
    case fade
    /// The card as it is.
    case none
  }

  /// Reduce Motion's fade-in of the card.
  public static let fadeDuration = 0.3

  /// Only the first launch of a profile, signed out, never under automation, and (as the glass intro) not with the app's
  /// animations off: the ripple, or the fade with Reduce Motion (or when the ripple can't be drawn).
  public static func mode(signedOut: Bool, firstLaunch: Bool, automated: Bool, animationsAllowed: Bool = true,
                          reduceMotion: Bool, canDrawRipple: @autoclosure () -> Bool = true) -> Mode {
    guard signedOut, firstLaunch, !automated, animationsAllowed else { return .none }
    return reduceMotion || !canDrawRipple() ? .fade : .ripple
  }

  /// The intro intercepts presses. Moving the pointer, scrolling or a modifier alone pass.
  public static func isPress(_ event: NSEvent.EventType) -> Bool {
    switch event {
    case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown: return true
    default: return false
    }
  }

  /// A window another app put up while the intro played is a pop-up that comes in front of the card at its end, with
  /// the focus, only when it's a prompt: an app with no place in the Dock (macOS's permission and password asks come from
  /// such agents) or one of the prompt owners (`IntroStage.promptOwners`). An ordinary app's new window (one opened
  /// behind, a second document, a hover window) stays where it is, and Dew keeps the focus the person gave it with Get
  /// started, rather than handing it back to the app they were on. It goes by whose window it is, not what
  /// it is, so a Dock app's own sign-in window waits and a menu-bar app's ordinary one comes forward.
  public static func isPopup(ownerIsRegularApp: Bool, ownerName: String?, promptOwners: Set<String>) -> Bool {
    !ownerIsRegularApp || ownerName.map(promptOwners.contains) == true
  }

  /// Of the other apps' `windows` on screen as the intro begins, those that aren't pop-ups at its end: all but a prompt's
  /// (`prompts`: the owners whose windows are macOS prompts). The intro doesn't wait for a prompt already up: it's held
  /// like one that comes while it plays, under the intro, then in front of the card.
  public static func windowsAtStart(_ windows: [(number: Int, owner: String?)], promptOwners prompts: Set<String>) -> Set<Int> {
    Set(windows.filter { $0.owner.map(prompts.contains) != true }.map(\.number))
  }

  /// A test or tool launch (as `AppDelegate.isAutomatedRun`: an E2E run, a UI scenario, `--skip-onboarding`), or
  /// `--skip-intro`.
  public static func isAutomated(arguments: [String]) -> Bool {
    TestLaunch.isAutomated(arguments) || DevLaunch.skipsOnboarding(arguments) || DevLaunch.skipsIntro(arguments)
  }

  /// A dev copy or test run (`LaunchOptions.isDevOrTestLaunch`), or a launch kept behind the app in front
  /// (`AppActivation.suppressedAtLaunch`): no intro, the sign-in card's or the glass, and it isn't counted as played. It
  /// covers the screen and takes every click while it plays, whatever app is in front. `--intro` plays it anyway, as
  /// `--intro-frames` captures do in a build with the test harness (`TestLaunch.isCompiled`; there are none without it).
  public static func isHeldBack(devOrTest: Bool, background: Bool, arguments: [String]) -> Bool {
    guard devOrTest || background else { return false }
    return !arguments.contains { $0 == "--intro" || (TestLaunch.isCompiled && $0.hasPrefix("--intro-frames=")) }
  }
}

/// Whether a profile has had its intro (in the profile's defaults): it plays once.
public struct FirstLaunchIntroStore {
  public static let playedKey = "firstLaunchIntroPlayed"
  public let defaults: UserDefaults

  public init(defaults: UserDefaults) { self.defaults = defaults }

  public var hasPlayed: Bool { defaults.bool(forKey: Self.playedKey) }

  public func markPlayed() { defaults.set(true, forKey: Self.playedKey) }

  /// A profile that never had the intro nor finished setup (an existing account's profile has, so an update doesn't
  /// replay it there).
  public func isFirstLaunch(setupCompleted: Bool) -> Bool { !hasPlayed && !setupCompleted }
}

// MARK: Easing (the mock's)

public enum IntroEase {
  public static func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
  public static func progress(_ t: Double, _ start: Double, _ dur: Double) -> Double { clamp01((t - start) / dur) }
  public static func easeOutCubic(_ x: Double) -> Double { 1 - pow(1 - x, 3) }
  public static func easeInOutCubic(_ x: Double) -> Double { x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2 }
  public static func easeOutBack(_ x: Double, _ s: Double = 1.7) -> Double { 1 + (s + 1) * pow(x - 1, 3) + s * pow(x - 1, 2) }
  public static func smoothstep(_ x: Double) -> Double { x * x * (3 - 2 * x) }

  /// A CSS cubic-bezier(x1, y1, x2, y2) easing at x (0…1).
  public static func bezier(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
    if x <= 0 { return 0 }
    if x >= 1 { return 1 }
    func bx(_ t: Double) -> Double { 3 * (1 - t) * (1 - t) * t * x1 + 3 * (1 - t) * t * t * x2 + t * t * t }
    func by(_ t: Double) -> Double { 3 * (1 - t) * (1 - t) * t * y1 + 3 * (1 - t) * t * t * y2 + t * t * t }
    func dbx(_ t: Double) -> Double { 3 * (1 - t) * (1 - t) * x1 + 6 * (1 - t) * t * (x2 - x1) + 3 * t * t * (1 - x2) }
    var t = x
    for _ in 0..<8 {
      let d = dbx(t)
      if abs(d) < 1e-6 { break }
      t -= (bx(t) - x) / d
      t = min(1, max(0, t))
    }
    return by(t)
  }
}

// MARK: Where a part is

/// A part of the card on its way in: faded, scaled, moved (points) and blurred until it's in place.
public struct IntroRevealState: Equatable, Sendable {
  public var opacity = 1.0
  public var scale = 1.0
  public var dx = 0.0
  public var dy = 0.0
  public var blur = 0.0

  public init(opacity: Double = 1, scale: Double = 1, dx: Double = 0, dy: Double = 0, blur: Double = 0) {
    self.opacity = opacity
    self.scale = scale
    self.dx = dx
    self.dy = dy
    self.blur = blur
  }

  public static let shown = IntroRevealState()
}

/// The parts that come in with a plain reveal, in the order an intro brings them in.
public enum IntroPart: Hashable, Sendable {
  /// The sign-in buttons, one after another (`filled`: a solid control, never blurred).
  case button(Int, filled: Bool)
  case footer
  /// The app preview, as glass, and in it: its stoplights, its toolbar's icons, a workspace, the "+" under them, an
  /// favorite, the workspace's title, a sidebar row (`folder`: a folder with its card) and the page.
  case preview
  case previewStoplights
  case previewToolbar
  case workspace(Int)
  case workspacePlus
  case favorite(Int)
  case previewTitle
  case row(Int, folder: Bool)
  case page
}

public extension IntroTiming {
  /// Fades, rises (or slides), grows and sharpens in over `dur` from `start` (the mock's `Reveal`).
  func reveal(_ t: Double, _ start: Double, dur: Double = 0.45, dy: Double = 12, dx: Double = 0, scale: Double = 1,
              blur: Double = 6, back: Bool = false) -> IntroRevealState {
    let p = IntroEase.progress(t, start, dur)
    let e = back ? IntroEase.easeOutBack(p) : IntroEase.easeOutCubic(p)
    return IntroRevealState(opacity: IntroEase.easeOutCubic(p), scale: scale + (1 - scale) * e, dx: dx * (1 - e),
                            dy: dy * (1 - e), blur: p <= 0 || p >= 1 ? 0 : blur * (1 - IntroEase.easeOutCubic(p)))
  }

  /// A reveal with its opacity and blur on their own (shorter) clocks: fades in fast, settles slower (`SplitReveal`).
  func splitReveal(_ t: Double, _ start: Double, dur: Double, opacityDur: Double, blurDur: Double = 0, dy: Double = 0,
                   dx: Double = 0, scale: Double = 1, blur: Double = 0,
                   curve: (Double, Double, Double, Double) = (0.2, 0.8, 0.2, 1)) -> IntroRevealState {
    let e = IntroEase.bezier(curve.0, curve.1, curve.2, curve.3, IntroEase.progress(t, start, dur))
    let o = IntroEase.bezier(0, 0, 0.2, 1, IntroEase.progress(t, start, opacityDur))
    let b = IntroEase.progress(t, start, blurDur > 0 ? blurDur : dur)
    return IntroRevealState(opacity: o, scale: scale + (1 - scale) * e, dx: dx * (1 - e), dy: dy * (1 - e),
                            blur: b <= 0 || b >= 1 ? 0 : blur * (1 - b))
  }

  /// `part` at `t` on the sign-in's clock.
  func state(_ part: IntroPart, at t: Double) -> IntroRevealState {
    switch part {
    case let .button(i, filled):
      let start = buttons + Double(i) * buttonStep
      guard buttonOpacityDur > 0 else { return reveal(t, start, dur: buttonDur, dy: 10, blur: 4) }
      return splitReveal(t, start, dur: buttonDur, opacityDur: buttonOpacityDur, blurDur: buttonBlurDur, dy: buttonRise,
                         blur: filled ? 0 : buttonBlur)
    case .footer:
      return reveal(t, footer, dur: footerDur, dy: 0, blur: 0)
    case .preview:
      guard windowOpacityDur > 0 else { return reveal(t, window, dur: windowDur, dy: 0, dx: 40, scale: 0.96, blur: 8) }
      return splitReveal(t, window, dur: windowDur, opacityDur: windowOpacityDur, blurDur: windowBlurDur, dx: windowDx,
                         scale: windowScale, blur: windowBlur, curve: (0.2, 0, 0, 1))
    case .previewStoplights:
      return reveal(t, window + 0.15, dy: 0, blur: 0)
    case .previewToolbar:
      return reveal(t, window + 0.2, dy: 0, blur: 0)
    case .workspace(let i):
      return reveal(t, rail + Double(i) * 0.06, dur: 0.4, dy: 0, scale: 0.5, blur: 2, back: true)
    case .workspacePlus:
      return reveal(t, rail + 0.18, dur: 0.4, dy: 0, scale: 0.5, blur: 2, back: true)
    case .favorite(let i):
      return reveal(t, favorites + Double(i) * 0.05, dur: 0.42, dy: 0, scale: 0.6, blur: 3, back: true)
    case .previewTitle:
      return reveal(t, title, dy: 6, blur: 3)
    case let .row(i, folder):
      return reveal(t, rowStart + Double(i) * rowStep, dur: folder ? 0.5 : 0.45, dy: 8, blur: 3)
    case .page:
      return reveal(t, page, dur: pageDur, dy: 26, scale: 0.98, blur: pageBlur)
    }
  }

  /// The window's own stoplights' opacity.
  func stoplights(at t: Double) -> Double {
    IntroEase.easeOutCubic(IntroEase.progress(t, lights >= 0 ? lights : buttons, lights >= 0 ? footerDur : 0.45))
  }

  // MARK: The name and the line

  /// The mark spinning and springing in: its turn (degrees), scale and opacity.
  func mark(at t: Double) -> (rotation: Double, scale: Double, opacity: Double) {
    let p = IntroEase.progress(t, name, 0.6)
    return (-140 * (1 - IntroEase.easeOutCubic(p)), 0.2 + 0.8 * IntroEase.easeOutBack(p, 2.2),
            IntroEase.easeOutCubic(min(1, p * 1.8)))
  }

  /// "Dew" beside the mark: wiped in (`mask`: where the wipe's soft edge starts and ends, 0…1 across the word) or
  /// blurred and faded in.
  func word(at t: Double) -> (opacity: Double, dx: Double, blur: Double, mask: (Double, Double)?) {
    let p = IntroEase.progress(t, name + wordDelay, wordDur)
    if wordMask > 0 {
      let w = IntroEase.easeOutCubic(p) * 1.35
      return (1, -8 * (1 - IntroEase.easeOutCubic(p)), p <= 0 || p >= 1 ? 0 : 3 * (1 - p),
              (min(1, max(0, w - 0.35)), min(1, max(0.001, w))))
    }
    let e = IntroEase.bezier(0.2, 0, 0, 1, p)
    return (e, -6 * (1 - e), p <= 0 || p >= 1 ? 0 : 6 * (1 - e), nil)
  }

  /// A letter of "welcome home" typed in: the `index`th letter (the line break doesn't count) on line `line`.
  func letterOpacity(at t: Double, index: Int, line: Int) -> Double {
    let start = type + Double(index) * perChar + (line > 0 ? linePause : 0)
    return IntroEase.bezier(0.2, 0, 0, 1, IntroEase.progress(t, start, charFade))
  }

  /// A letter of "Dew" typed in beside the mark (`dewType`): the `index`th.
  func dewLetterOpacity(at t: Double, index: Int) -> Double {
    guard dewType >= 0 else { return 1 }
    return IntroEase.bezier(0.2, 0, 0, 1, IntroEase.progress(t, dewType + Double(index) * dewPerChar, charFade))
  }

  /// How much of "Dew" shows beside the mark (0 the mark alone, 1 the whole name), smoothly as it types: what keeps the
  /// pair centered.
  func dewTyped(at t: Double) -> Double {
    guard dewType >= 0 else { return 1 }
    return IntroEase.bezier(0.4, 0, 0.2, 1, IntroEase.progress(t, dewType, 2 * dewPerChar + charFade))
  }

  /// The pair rising from the glass's middle to its place above the line (0 → 1).
  func dewLift(at t: Double) -> Double {
    guard dewType >= 0 else { return 1 }
    return IntroEase.bezier(0.35, 0, 0.25, 1, IntroEase.progress(t, lift, liftDur))
  }

  /// The `index`th of the three strokes popping: its scale and opacity.
  func stroke(at t: Double, index: Int) -> (scale: Double, opacity: Double) {
    let start = spark + Double(index) * sparkStep
    let pop = sparkFromScale + (1 - sparkFromScale) * IntroEase.easeOutBack(IntroEase.progress(t, start, sparkDur), sparkBack)
    let opacity = sparkOpacityDur > 0 ? IntroEase.progress(t, start, sparkOpacityDur)
      : IntroEase.clamp01((pop - sparkFromScale) / max(0.01, 1 - sparkFromScale))
    return (pop, opacity)
  }

  /// The glide of the name and the line from the ripple's glass to their places (0 → 1).
  func glide(at t: Double) -> Double {
    let p = IntroEase.progress(t, move, moveDur)
    return moveCurve > 0 ? IntroEase.bezier(0.35, 0, 0.25, 1, p) : IntroEase.easeInOutCubic(p)
  }

  // MARK: The glass (ripple's clock)

  /// The card's glass at ripple time `tr`.
  func glass(at tr: Double) -> Double {
    let p = IntroEase.progress(tr, glassStart, glassDur)
    return glassCurve > 1.5 ? IntroEase.smoothstep(p) : glassCurve > 0 ? IntroEase.bezier(0.4, 0, 0.2, 1, p) : IntroEase.easeInOutCubic(p)
  }

  /// Dark: the card's frost, ahead of its tint (`glassBlurLeadDark`).
  func frost(at tr: Double) -> Double { glass(at: tr + glassBlurLeadDark) }

  /// The words' ink at ripple time `tr`: white (0) → the card's text color (1).
  func ink(at tr: Double) -> Double {
    if inkStartT >= 0 { return IntroEase.bezier(0.4, 0, 0.2, 1, IntroEase.progress(tr, inkStartT, inkDurT)) }
    return IntroEase.easeInOutCubic(IntroEase.progress(glass(at: tr), inkFrom, max(0.01, inkTo - inkFrom)))
  }

  /// Light's ink wipe: when glyph `i` starts turning (0 the mark, 1–7 "Dew", 8–14 "welcome", 15–18 "home"; the
  /// three lines side by side, left to right, so no line waits white on brightening glass).
  func inkGlyphStart(_ i: Int) -> Double {
    guard inkWipeLineStep > 0 else { return inkWipeStart + Double(i) * inkWipeStagger }
    let (line, place) = i < 8 ? (0, i) : i < 15 ? (1, i - 8) : (2, i - 15)
    return inkWipeStart + Double(line) * inkWipeLineStep + Double(place) * inkWipeStagger
  }

  /// Glyph `i`'s ink at ripple time `tr` (light): white (0) → the text color (1); the whole word's ink without a wipe.
  func inkGlyph(_ i: Int, at tr: Double) -> Double {
    guard inkWipeStart >= 0 else { return ink(at: tr) }
    let p = IntroEase.progress(tr, inkGlyphStart(i), inkWipeDur)
    return inkWipeCurve > 0 ? IntroEase.easeInOutCubic(p) : IntroEase.bezier(0.4, 0, 0.2, 1, p)
  }

  /// The glyphs of the ink's wipe.
  static let inkGlyphs = 19

  /// The whole wipe's progress at ripple time `tr` (the ink's, without a wipe).
  func inkWipe(at tr: Double) -> Double {
    guard inkWipeStart >= 0 else { return ink(at: tr) }
    let end = (0..<Self.inkGlyphs).map(inkGlyphStart).max()! + inkWipeDur
    return IntroEase.progress(tr, inkWipeStart, end - inkWipeStart)
  }

  /// The white type's shadow (0…1 of `inkShadowOpacity`) at ripple time `tr`: full until the ink has mostly turned (it
  /// keeps the outline through the crossover), then gone with it.
  func inkShadow(at tr: Double) -> Double {
    let wipe = inkWipe(at: tr)
    return wipe < 0.8 ? 1 : (1 - wipe) / 0.2
  }

  /// Dark's tint at ripple time `tr` with the card's glass at `glass` (0…1): on its own ramp, or with the glass.
  func darkTint(at tr: Double, glass: Double) -> Double {
    guard darkTintDur > 0 else { return glass }
    let p = IntroEase.progress(tr, glassStart, darkTintDur)
    return darkTintCurve > 0 ? IntroEase.smoothstep(p) : IntroEase.easeOutCubic(p)
  }

  /// The ripple's sheet (and its darkening) at ripple time `tr`: it leaves as the card's glass arrives.
  func sheet(at tr: Double) -> Double {
    if rippleFadeStart < 0 { return 1 - glass(at: tr) }
    return 1 - IntroEase.easeInOutCubic(IntroEase.progress(tr, rippleFadeStart, rippleFadeDur))
  }

  /// The band of light crossing the card's glass at ripple time `tr`: how far across (0…1, eased), its width (points)
  /// and strength; nil when it isn't crossing.
  func band(at tr: Double, dark: Bool) -> (position: Double, width: Double, strength: Double)? {
    guard glassSweep > 0 else { return nil }
    let own = sweepStart >= 0
    let p = IntroEase.progress(tr, own ? sweepStart : glassStart, own ? sweepDur : glassDur * 1.6)
    guard p > 0, p < 1 else { return nil }
    return (sweepLinear > 0 ? p : IntroEase.bezier(0.45, 0, 0.55, 1, p), own ? 188 : 260,
            dark && glassSweepDark >= 0 ? glassSweepDark : glassSweep)
  }

  /// The sunrise's glow low in the card at ripple time `tr` (with the card's glass at `glass`), and whether it's dark's.
  func sunGlow(at tr: Double, dark: Bool, glass: Double) -> (strength: Double, dark: Bool) {
    guard sunGlow > 0 else { return (0, false) }
    let darkGlow = dark && sunGlowDark >= 0
    let peak = darkGlow ? sunGlowDark : sunGlow
    let end = darkGlow && sunGlowEndDark >= 0 ? sunGlowEndDark : sunGlowEnd
    let from = sunGlowStart >= 0 ? sunGlowStart : glassStart + glassDur
    let p = IntroEase.progress(tr, from, max(0.05, end - from))
    let fade = sunGlowStart >= 0 ? IntroEase.smoothstep(p) : IntroEase.bezier(0.42, 0, 0.58, 1, p)
    return (peak * glass * (1 - fade), darkGlow)
  }

  // MARK: How long

  /// Ripple time when the ripple's overlay shows nothing more (its sheet gone).
  var rippleEnd: Double { rippleFadeStart < 0 ? glassStart + glassDur : rippleFadeStart + rippleFadeDur }

  /// Sign-in time when every part is in place: the card is at rest. `rows`, `favorites` and `workspaces`: the preview's.
  func settled(rows: Int = 9, favorites favoriteCount: Int = 6, workspaces: Int = 3) -> Double {
    let ripple = [rippleEnd, sunGlowDark >= 0 && sunGlowEndDark >= 0 ? max(sunGlowEnd, sunGlowEndDark) : sunGlowEnd,
                  sweepStart >= 0 ? sweepStart + sweepDur : glassStart + glassDur * 1.6,
                  inkStartT >= 0 ? inkStartT + inkDurT : glassStart + glassDur, glassStart + darkTintDur,
                  inkWipeStart >= 0 ? (0..<Self.inkGlyphs).map(inkGlyphStart).max()! + inkWipeDur : 0].map { $0 - signStart }
    let sign = [
      name + 0.6, name + wordDelay + wordDur, type + 10 * perChar + linePause + charFade,
      spark + 2 * sparkStep + max(sparkDur, sparkOpacityDur), move + moveDur,
      buttons + 3 * buttonStep + max(buttonDur, buttonOpacityDur, buttonBlurDur), footer + footerDur,
      lights >= 0 ? lights + footerDur : buttons + 0.45,
      window + max(windowDur, windowOpacityDur, windowBlurDur), window + 0.2 + 0.45,
      rail + Double(max(0, workspaces - 1)) * 0.06 + 0.4, rail + 0.18 + 0.4,
      self.favorites + Double(max(0, favoriteCount - 1)) * 0.05 + 0.42, title + 0.45,
      rowStart + Double(max(0, rows - 1)) * rowStep + 0.5, page + pageDur,
    ]
    return (sign + ripple).max() ?? end
  }
}

// MARK: The clock

/// The intro at a moment: what the card and the ripple's overlay show.
public struct IntroFrame: Equatable, Sendable {
  /// The ripple's clock (`IntroTiming`).
  public var rippleTime: Double
  /// The sign-in's clock; `.infinity` at rest. With a welcome that waits (`IntroTiming.holdAt`) it stops there until
  /// it's pressed, as the ripple's does.
  public var signTime: Double
  /// The writing's clock (the mark, the name, "welcome home", the strokes and the welcome's button): the sign-in's, but
  /// running on through the wait.
  public var writeTime: Double
  /// The welcome's Get started button: how much of it shows (0…1).
  public var welcome: Double
  /// Waiting for Get started: the welcome is held.
  public var holding: Bool
  /// The card's own glass, and dark's frost ahead of it.
  public var glass: Double
  public var frost: Double
  /// The words' ink, white (0) → the card's text color (1); nil: the text color.
  public var ink: Double?
  /// The ripple's sheet (and its darkening).
  public var sheet: Double
  /// The ripple's overlay still shows something.
  public var showsRipple: Bool
  /// Every part is in place: the card is at rest, and takes clicks and keys again.
  public var isFinished: Bool

  public init(rippleTime: Double, signTime: Double, writeTime: Double? = nil, welcome: Double = 0, holding: Bool = false,
              glass: Double, frost: Double, ink: Double?, sheet: Double, showsRipple: Bool, isFinished: Bool) {
    self.rippleTime = rippleTime
    self.signTime = signTime
    self.writeTime = writeTime ?? signTime
    self.welcome = welcome
    self.holding = holding
    self.glass = glass
    self.frost = frost
    self.ink = ink
    self.sheet = sheet
    self.showsRipple = showsRipple
    self.isFinished = isFinished
  }

  /// At rest: everything in place, no ripple.
  public static let settled = IntroFrame(rippleTime: .infinity, signTime: .infinity, glass: 1, frost: 1, ink: nil, sheet: 0,
                                         showsRipple: false, isFinished: true)
  /// Before the first frame: nothing of the card shows yet.
  public static let hidden = IntroFrame(rippleTime: -.infinity, signTime: -.infinity, glass: 0, frost: 0, ink: 0, sheet: 1,
                                        showsRipple: true, isFinished: false)
}

/// How much of the name the ring wiping the glass's dew shows (`IntroTiming.nameByRing`), in the name's own points.
public enum IntroNameMask: Equatable, Sendable {
  /// All of it: the card at rest, the name not brought in by the ring, or the ring past all of it.
  case open
  /// None of it.
  case hidden
  /// A disc from the ring's middle, `radius` wide with a `soft` edge.
  case ring(radius: Double, soft: Double)

  /// The mask at `rippleTime`. While the intro plays, the name stays hidden until the ring can show it: the ring known
  /// (`ring`, in card points: when it starts, how fast it grows, its soft edge) and the name measured (`reach`: its
  /// farthest point from the ring's middle, in its own points at `scale`; nil before its first layout). Missing either,
  /// hidden, never open: a card laid out while a macOS password prompt held the intro back showed the mark on the glass
  /// before the drop (25 Nov).
  public static func at(isComplete: Bool, nameByRing: Double, rippleTime: Double,
                        ring: (start: Double, speed: Double, soft: Double)?, scale: Double, reach: Double?) -> IntroNameMask {
    if isComplete || nameByRing <= 0 { return .open }
    guard let ring, let reach, scale > 0 else { return .hidden }
    let r = ring.speed * (rippleTime - ring.start) / scale, soft = ring.soft / scale
    guard r > 0 else { return .hidden }
    return r - soft >= reach ? .open : .ring(radius: r, soft: soft)
  }
}

/// The card's side of the one clock: the glass intro's (seconds since its first frame on screen) gives each frame, and a
/// click or Escape can advance to the welcome without losing the ending.
public struct FirstLaunchIntroClock: Sendable {
  public let timing: IntroTiming
  /// Sign-in time when the card is at rest (`IntroTiming.settled`).
  public let settledAt: Double
  public private(set) var skipped = false
  private var lead: Double = 0

  /// Advance both the glass and the writing, then wait for a separate Get started press.
  @discardableResult
  public mutating func jumpToWelcome(at tr: Double) -> Bool {
    guard !skipped, timing.holdAt >= 0, resumedAt == nil, lead == 0 else { return false }
    let ready = max(timing.holdAt, timing.signStart + timing.welcome + timing.welcomeDur)
    guard tr < ready else { return false }
    lead = ready - tr
    return true
  }

  /// When Get started was pressed (the glass's clock), with a welcome that waits (`IntroTiming.holdAt`).
  public private(set) var resumedAt: Double?

  public init(timing: IntroTiming = .current, settledAt: Double? = nil) {
    self.timing = timing
    self.settledAt = settledAt ?? timing.settled()
  }

  /// The frame at the glass's time `tr` (seconds since its first frame on screen). With a welcome that waits, the story
  /// (`rippleTime`, `signTime`) stops at `holdAt` until Get started is pressed and runs on from there, while the writing
  /// (`writeTime`) keeps the real clock.
  public func frame(rippleTime tr: Double) -> IntroFrame {
    let story = storyTime(tr)
    let t = story - timing.signStart
    guard !skipped, t < settledAt else { return .settled }
    return IntroFrame(rippleTime: story, signTime: t, writeTime: tr + lead - timing.signStart, welcome: welcome(at: tr),
                      holding: holding(at: tr), glass: timing.glass(at: story), frost: timing.frost(at: story),
                      ink: timing.ink(at: story), sheet: timing.sheet(at: story), showsRipple: story < timing.rippleEnd,
                      isFinished: false)
  }

  /// The story's time at the glass's `tr`: held at `holdAt` until Get started, then on from there.
  public func storyTime(_ tr: Double) -> Double {
    let tr = tr + lead
    let hold = timing.holdAt
    guard hold >= 0, tr > hold else { return tr }
    guard let resumedAt else { return hold }
    return hold + max(0, tr - max(resumedAt + lead, hold))
  }

  /// Waiting for Get started at `tr`.
  public func holding(at tr: Double) -> Bool { timing.holdAt >= 0 && !skipped && resumedAt == nil && tr + lead >= timing.holdAt }

  /// How much of the welcome's button shows at `tr`: in once the words are written, gone fast once pressed.
  public func welcome(at tr: Double) -> Double {
    guard timing.holdAt >= 0, !skipped else { return 0 }
    let shown = IntroEase.easeOutCubic(IntroEase.progress(tr + lead - timing.signStart, timing.welcome, timing.welcomeDur))
    guard let resumedAt else { return shown }
    return shown * (1 - IntroEase.easeOutCubic(IntroEase.progress(tr, resumedAt, timing.welcomeOut)))
  }

  /// Get started is pressed at `tr` (the glass's clock): the story runs on. Only once, and only while it's waiting for it
  /// with the button in (more than half shown); true if it did.
  @discardableResult
  public mutating func resume(at tr: Double) -> Bool {
    guard resumedAt == nil, timing.holdAt >= 0, !skipped, welcome(at: tr) > 0.5 else { return false }
    resumedAt = tr
    return true
  }

  /// Straight to the end state.
  public mutating func skip() { skipped = true }
}
