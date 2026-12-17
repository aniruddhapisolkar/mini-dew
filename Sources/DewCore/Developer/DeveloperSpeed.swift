import Foundation

/// Developer mode's Speed, this Mac's (`Preferences.developerSpeedFactor`), Normal while developer mode is off: a factor
/// from 2× faster to 100× slower (the Developer menu's slider, or one of these choices), and what it slows
/// (`Preferences.developerSlowsWholeClock`, "Slow the whole clock", on by default). Normal costs nothing: nothing is set,
/// watched or polled.
/// - **The whole clock** (on): Core Animation on every Dew window (its root layer's `speed`), which every move of Dew's
///   runs on, and the Chromium pages' CSS and Web Animations (the protocol's `Animation.setPlaybackRate`), only while it's
///   set. Nothing in `Motion` takes it: the window's clock slows the moves already.
/// - **Dew's moves** (off): Dew's own designed moves only (`Motion.developerFactor`, design rule M1): every move through
///   `withAppAnimation`, `AnimationPolicy`, `Motion.duration` / `Motion.response` / `Motion.scaled`. Loop periods and
///   waits keep theirs (design rule M1), the first-launch intro takes none of it (design rule P4), and the rest of the app
///   and the pages run as ever.
public enum DeveloperSpeed: String, CaseIterable, Sendable {
  case hundredTimesSlower = "100x-slower"
  case tenTimesSlower = "10x-slower"
  case fourTimesSlower = "4x-slower"
  case twiceSlower = "2x-slower"
  case normal
  case twiceFaster = "2x-faster"

  /// How much longer a move takes (`Motion.developerFactor` for Dew's moves).
  public var lengthFactor: Double {
    switch self {
    case .hundredTimesSlower: return 100
    case .tenTimesSlower: return 10
    case .fourTimesSlower: return 4
    case .twiceSlower: return 2
    case .normal: return 1
    case .twiceFaster: return 0.5
    }
  }

  /// How fast time runs (the whole clock: a layer's `speed`, a page's playback rate).
  public var rate: Double { 1 / lengthFactor }

  public var title: String {
    switch self {
    case .hundredTimesSlower: return "100× slower"
    case .tenTimesSlower: return "10× slower"
    case .fourTimesSlower: return "4× slower"
    case .twiceSlower: return "2× slower"
    case .normal: return "Normal"
    case .twiceFaster: return "2× faster"
    }
  }

  /// Its command (`developer.speed.4x-slower`…), in the command bar and for Dew Agent.
  public var commandID: CommandID { CommandID(rawValue: "developer.speed.\(rawValue)") }
  /// "Slow the whole clock" flipped (the command bar and Dew Agent; the Developer menu's checkbox).
  public static let wholeClockCommandID = CommandID(rawValue: "developer.speed.wholeClock")
  /// Every Speed command: the choices, then the checkbox's.
  public static var commandIDs: [CommandID] { allCases.map(\.commandID) + [wholeClockCommandID] }

  /// The choice that is exactly `lengthFactor`, nil between two (the slider's).
  public static func matching(_ lengthFactor: Double) -> DeveloperSpeed? {
    allCases.first { abs($0.lengthFactor - lengthFactor) < 0.0005 }
  }

  /// Speed's factors, 2× faster to 100× slower: the slider's ends.
  public static let factors: ClosedRange<Double> = 0.5...100

  /// A factor as a person reads it: a choice's title ("10× slower", "Normal"), else "37× slower", "1.4× faster" (one
  /// decimal under 10).
  public static func title(lengthFactor: Double) -> String {
    if let choice = matching(lengthFactor) { return choice.title }
    return "\(short(lengthFactor))× \(lengthFactor < 1 ? "faster" : "slower")"
  }

  /// Beside the slider: "Normal", "2× faster", "37×" (slower goes without saying on its long side).
  public static func sliderLabel(lengthFactor: Double) -> String {
    if matching(lengthFactor) == .normal { return "Normal" }
    return lengthFactor < 1 ? title(lengthFactor: lengthFactor) : "\(short(lengthFactor))×"
  }

  /// "37", "2.5", "1.4" (how many times faster, under 1): inside `title(lengthFactor:)` and `sliderLabel`.
  public static func short(_ lengthFactor: Double) -> String {
    let shown = lengthFactor < 1 ? 1 / lengthFactor : lengthFactor
    let rounded = shown < 10 ? (shown * 10).rounded() / 10 : shown.rounded()
    return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
  }

  /// The slider's position for `lengthFactor`, 0 (2× faster) to 1 (100× slower), on a log scale, so the slow end isn't all
  /// spent between 50× and 100×.
  public static func sliderPosition(lengthFactor: Double) -> Double {
    let f = min(max(lengthFactor, factors.lowerBound), factors.upperBound)
    return (log10(f) - log10(factors.lowerBound)) / (log10(factors.upperBound) - log10(factors.lowerBound))
  }

  /// The factor at the slider's `position` (0 to 1): a choice's exactly within about 4 % of it (2× faster, Normal, 2×,
  /// 4×, 10×, 100×), so it's easy to land on one; else to a tenth under 10× slower, a whole number above, and to a tenth
  /// of how many times faster under Normal ("1.4× faster").
  public static func lengthFactor(sliderPosition position: Double) -> Double {
    let p = min(max(position, 0), 1)
    let raw = pow(10, log10(factors.lowerBound) + p * (log10(factors.upperBound) - log10(factors.lowerBound)))
    if let near = allCases.first(where: { abs(log10($0.lengthFactor) - log10(raw)) < 0.018 }) { return near.lengthFactor }
    if raw < 1 { return 1 / ((10 / raw).rounded() / 10) }
    return raw < 10 ? (raw * 10).rounded() / 10 : raw.rounded()
  }

  /// Dew's moves as the preferences read now (`Preferences.developerMovesFactor`: Normal while developer mode is off or
  /// while the whole clock is slowed instead): `Motion.developerFactor`. The whole clock's layers and pages are the app's
  /// (`DeveloperTools`).
  @MainActor public static func applyMotionFactors(_ preferences: Preferences) {
    let factor = preferences.developerMovesFactor
    if Motion.developerFactor != factor { Motion.developerFactor = factor }
  }
}
