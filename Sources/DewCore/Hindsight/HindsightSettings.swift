import Foundation
import Observation

/// Hindsight: Dew keeps the text of pages the person reads, on this Mac, so they can find them
/// by what they said. These are its settings, kept per Mac in the account's defaults: what's kept never leaves the Mac,
/// so neither does the choice to keep it.
public struct HindsightSettings: Codable, Equatable, Sendable {
  /// Dew's keep period when the person hasn't chosen one. A change here reaches text already kept for everyone still on
  /// the default: intentional, the default applies retrospectively.
  public static let defaultKeepMonths = 12

  /// Off until the person turns it on.
  public var isOn = false
  /// nil: Dew's default (`defaultKeepMonths`, whatever it is then); a number of months: the person's choice; 0: always.
  public var keepMonths: Int?
  /// Kinds of sites left out unless the person adds them.
  public var alsoKeep: Set<HindsightCategory> = []
  /// Sites the person said not to keep ("Don't keep this site"), as `AgentSite.site` names them.
  public var excludedSites: Set<String> = []
  /// Nothing is kept until then; `distantFuture`: until it's resumed.
  public var pausedUntil: Date?

  public init(isOn: Bool = false, keepMonths: Int? = nil, alsoKeep: Set<HindsightCategory> = [], excludedSites: Set<String> = [],
              pausedUntil: Date? = nil) {
    self.isOn = isOn; self.keepMonths = keepMonths; self.alsoKeep = alsoKeep; self.excludedSites = excludedSites
    self.pausedUntil = pausedUntil
  }

  public func isPaused(now: Date = Date()) -> Bool { pausedUntil.map { $0 > now } ?? false }

  /// The months in force: the person's choice, else Dew's default. 0: always.
  public var effectiveKeepMonths: Int { keepMonths ?? Self.defaultKeepMonths }

  /// Text read before this is deleted; nil when it's kept always. The keep period is a rule over what's kept, never a
  /// stamp on it: a shorter one deletes older text at once, a longer one keeps text longer from now on (nothing deleted
  /// comes back).
  public func cutoff(now: Date, calendar: Calendar = .current) -> Date? {
    let months = effectiveKeepMonths
    guard months > 0 else { return nil }
    return calendar.date(byAdding: .month, value: -months, to: now)
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    isOn = try c.decodeIfPresent(Bool.self, forKey: .isOn) ?? false
    keepMonths = try c.decodeIfPresent(Int.self, forKey: .keepMonths)
    // A kind a later build added and this one doesn't know is dropped, not a reason to lose the rest.
    let kinds = try c.decodeIfPresent([String].self, forKey: .alsoKeep) ?? []
    alsoKeep = Set(kinds.compactMap(HindsightCategory.init(rawValue:)))
    excludedSites = Set(try c.decodeIfPresent([String].self, forKey: .excludedSites) ?? [])
    pausedUntil = try c.decodeIfPresent(Date.self, forKey: .pausedUntil)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(isOn, forKey: .isOn)
    try c.encodeIfPresent(keepMonths, forKey: .keepMonths)
    try c.encode(alsoKeep.map(\.rawValue).sorted(), forKey: .alsoKeep)
    try c.encode(excludedSites.sorted(), forKey: .excludedSites)
    try c.encodeIfPresent(pausedUntil, forKey: .pausedUntil)
  }

  private enum CodingKeys: String, CodingKey { case isOn, keepMonths, alsoKeep, excludedSites, pausedUntil }
}

/// Hindsight's settings, observed by Settings and read by the capturer. Saved as JSON under one defaults key.
@MainActor
@Observable
public final class HindsightPreferences {
  public static let key = "hindsight"
  @ObservationIgnored private let defaults: UserDefaults

  public var settings: HindsightSettings {
    didSet {
      guard settings != oldValue, let data = try? JSONEncoder().encode(settings) else { return }
      defaults.set(data, forKey: Self.key)
    }
  }

  public init(defaults: UserDefaults) {
    self.defaults = defaults
    settings = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(HindsightSettings.self, from: $0) } ?? HindsightSettings()
  }
}

/// What Settings shows about the key and the set-aside copies, kept current by the app as the store opens (or doesn't),
/// so a row changes when Try again works rather than at the next redraw.
@MainActor
@Observable
public final class HindsightStatus {
  /// Why the key couldn't be had; nil while the store is open or opening.
  public var keyProblem: HindsightKeyProblem?
  /// Copies set aside because no key opened them, oldest first.
  public var lockedCopies: [HindsightOpening.LockedCopy] = []
  public init() {}
}
