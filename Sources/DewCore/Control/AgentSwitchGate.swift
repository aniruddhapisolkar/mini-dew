import Foundation

/// What a `dew` request gets while Settings › AI "Allow agents" is off: the real app keeps its socket open then, only so
/// Dew can ask the person "Let Claude Code use Dew?" (Allow turns the switch on and the command goes ahead; Not now
/// refuses it, exit 4). One question at a time, whoever asks. After the first Not now nobody is asked again for
/// `quietPeriod`, and after each later one for `laterQuietPeriod`, so at most once a day, until the switch goes on. Kept
/// in the Mac's settings (`init(defaults:)`, `save(to:)`), so a relaunch (every update is one) doesn't ask sooner.
public struct AgentSwitchGate: Sendable, Equatable {
  /// After the first Not now (or the question closed without an answer), commands are refused at once for this long.
  public static let quietPeriod: TimeInterval = 300
  /// After every Not now since the first, until the switch goes on.
  public static let laterQuietPeriod: TimeInterval = 24 * 60 * 60

  /// What describes Dew and touches nothing of the person's: answered while off without asking, so `dew mcp` starting
  /// with its client (which reads the catalog) or an agent's `dew help` doesn't bring up a question. The catalog's old
  /// name too: a `dew mcp` started before the update is told to restart (`DewCommands.handle`), not asked about.
  // lint: spelling-ok the catalog's old name, as a `dew mcp` started before the update sends it
  public static let answeredWhileOff: Set<String> = ["help", "version", "catalog", "catalogue"]

  public enum Decision: Sendable, Equatable {
    /// The switch is on, the request is one Dew answers anyway, or it's Dew Agent's.
    case run
    /// Ask the person (or wait on the question already open).
    case ask
    /// Exit 4 at once, without asking.
    case refuse(Refusal)
  }

  public enum Refusal: Sendable, Equatable {
    /// This Dew doesn't ask (dev copies and test runs, `AgentPermissions.asks`): off means off, as before.
    case off
    /// The person said Not now a moment ago.
    case notNow
    /// Dew is signed out: the window is the sign-in card, which draws no questions over it (exit 5, as for any command).
    case signedOut
  }

  /// An explicit Pause keeps requests quiet until the person enables access again.
  public var paused = false
  /// Until when Not now holds.
  public private(set) var quietUntil: Date?
  /// Whether the person has said Not now since the switch last went on: the next one is quiet for `laterQuietPeriod`.
  public private(set) var declinedBefore: Bool

  public init(quietUntil: Date? = nil, declinedBefore: Bool = false) {
    self.quietUntil = quietUntil
    self.declinedBefore = declinedBefore
  }

  static let pausedKey = "agentSwitchPaused"
  static let quietUntilKey = "agentSwitchQuietUntil"
  static let declinedBeforeKey = "agentSwitchDeclinedBefore"

  /// As saved in the Mac's settings (`save(to:)`).
  public init(defaults: UserDefaults) {
    self.init(quietUntil: defaults.object(forKey: Self.quietUntilKey) as? Date, declinedBefore: defaults.bool(forKey: Self.declinedBeforeKey))
    paused = defaults.bool(forKey: Self.pausedKey)
  }

  public func save(to defaults: UserDefaults) {
    if paused { defaults.set(true, forKey: Self.pausedKey) } else { defaults.removeObject(forKey: Self.pausedKey) }
    if let quietUntil { defaults.set(quietUntil, forKey: Self.quietUntilKey) } else { defaults.removeObject(forKey: Self.quietUntilKey) }
    if declinedBefore { defaults.set(true, forKey: Self.declinedBeforeKey) } else { defaults.removeObject(forKey: Self.declinedBeforeKey) }
  }

  /// `argv` is the request's, its command first; `asks` whether this Dew asks agents at all; `signedOut` whether Dew
  /// shows its sign-in card. `dewAgent`: the request is Dew Agent's own, from inside Dew. The switch is for outside
  /// agents; Dew Agent goes with Ask Dew, so it runs whatever the switch says. Each site still asks it as before.
  public func decide(_ argv: [String], isOn: Bool, asks: Bool, signedOut: Bool = false, dewAgent: Bool = false,
                     now: Date = Date()) -> Decision {
    if isOn || dewAgent || Self.isAnsweredWhileOff(argv) { return .run }
    guard asks, !paused else { return .refuse(.off) }
    if signedOut { return .refuse(.signedOut) }
    if let quietEnd = quietEnd(at: now), now < quietEnd { return .refuse(.notNow) }
    return .ask
  }

  /// `dew`, `dew help`, `dew version`, `dew catalog`, and any command's `--help`, read as `DewCommands.handle` reads
  /// it: by the same parser, so a `--help` that is an option's value (`--tab --help`) isn't help.
  public static func isAnsweredWhileOff(_ argv: [String]) -> Bool {
    guard let name = argv.first?.lowercased() else { return true }
    if answeredWhileOff.contains(name) { return true }
    guard let args = try? DewArguments(parsing: Array(argv.dropFirst())) else { return false }
    return args.has("help") || args.has("h")
  }

  /// Not now, or the question closed without an answer: quiet for `quietPeriod` the first time, then
  /// `laterQuietPeriod`.
  public mutating func declined(at now: Date = Date()) {
    quietUntil = now.addingTimeInterval(declinedBefore ? Self.laterQuietPeriod : Self.quietPeriod)
    declinedBefore = true
  }

  /// The switch went on (Allow, or Settings): a later Off asks again at once, and its first Not now is short again.
  public mutating func turnedOn() {
    paused = false
    quietUntil = nil
    declinedBefore = false
  }

  /// When the quiet ends (or ended). A quiet is never set more than `laterQuietPeriod` ahead, so one further off
  /// (by more than an hour, past a small correction to the clock) was set while the Mac's clock was ahead: it's over,
  /// rather than holding for days once the clock is put right.
  func quietEnd(at now: Date) -> Date? {
    guard let quietUntil, quietUntil.timeIntervalSince(now) <= Self.laterQuietPeriod + 60 * 60 else { return nil }
    return quietUntil
  }

  /// Whole minutes of quiet left, rounded up, for the refusal ("for 4 more minutes").
  public func minutesLeft(at now: Date = Date()) -> Int {
    guard let quietUntil = quietEnd(at: now) else { return 0 }
    return max(1, Int((quietUntil.timeIntervalSince(now) / 60).rounded(.up)))
  }

  /// The quiet left, for the refusal: "4 minutes" under an hour, else whole hours rounded up ("24 hours").
  public func timeLeftText(at now: Date = Date()) -> String {
    let minutes = minutesLeft(at: now)
    if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
    let hours = (minutes + 59) / 60
    return hours == 1 ? "1 hour" : "\(hours) hours"
  }
}
