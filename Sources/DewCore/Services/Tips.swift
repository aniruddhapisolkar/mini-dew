import Foundation
import Observation

/// A tip Dew shows until the person has seen it: it teaches how something works,
/// so it shows again when the account comes to a Mac it hasn't been used on after a long time away (`Tips.awaySeconds`).
/// A one-time question (setup, the SigmaOS offer) isn't a tip. Its raw value is its field in live sync's `tips` record,
/// so it stays a valid field name (letters and digits).
public enum Tip: String, CaseIterable, Sendable {
  /// A mini-window opened from another app: "Links from other apps open here", with the keys that keep the page or
  /// close it.
  case miniWindowLinks

  /// When what the tip teaches last changed (seconds since 1970): seen before then, it shows again on every Mac. Set it
  /// when a change makes the tip worth showing again. Nil: never.
  public var changed: Double? { nil }
}

/// Which tips the person has seen, kept with the account (its settings in its folder) and synced to their other Macs as
/// one record (`LiveSyncRecords.tipsRecord`). Every synced value is a time that only grows, so Macs merge them by taking
/// the larger one: a tip seen on any Mac is seen, and a "Reset tips" on any Mac reaches them all. Two Macs' clocks may
/// differ: a tip seen goes just past the reset it answers, and a reset just past every tip seen, whatever this Mac's
/// clock says (a reset from a Mac whose clock is ahead would otherwise keep a tip showing here until that time).
///
/// Coming back after a long time, on a new Mac (the same Mac doesn't reset): when the account arrives on a Mac it
/// hasn't been used on (this folder hadn't finished setup when its tips were first kept), and its last activity on any
/// Mac (the synced `active`) was 60 days or more before then, the teaching tips show again on this Mac. Known at the
/// first sync that brings the account's tips in.
@MainActor
@Observable
public final class Tips {
  /// The account's settings key holding `Stored` as JSON.
  public static let defaultsKey = "tips"
  /// Before tips were kept here: the mini-window tip's flag, in the account's settings.
  public static let legacyMiniWindowKey = "miniWindowExternalTipShown"
  /// How long away counts as a long time: 60 days.
  public static let awaySeconds: Double = 60 * 24 * 60 * 60

  public struct Stored: Codable, Equatable, Sendable {
    // Synced (the `tips` record's fields).
    /// When each tip was seen (seconds), by `Tip` raw value.
    public var seen: [String: Double] = [:]
    /// The last "Reset tips", on any Mac.
    public var resetAll: Double?
    /// The account's last active day on any Mac: the time it was first used that day (a key, a click or a scroll in Dew).
    public var active: Double?
    // This Mac's own.
    /// When the account came to this Mac, until the first sync that brings its tips in tells whether it had been away.
    public var arrived: Double?
    /// The teaching tips seen before this show again here (the account came back to this Mac after a long time).
    public var resetAway: Double?

    public init() {}
  }

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let isOn: @MainActor () -> Bool
  @ObservationIgnored private let calendar: Calendar
  /// The end of the day `active` was noted (seconds): until then, noting activity is one comparison.
  @ObservationIgnored private var activeDayEnd = -Double.infinity
  public private(set) var stored: Stored { didSet { if stored != oldValue { save() } } }

  /// - Parameters:
  ///   - defaults: the account's settings.
  ///   - isOn: Settings › Tips (`Preferences.enableNudges`): off, no tip shows (and none is marked seen).
  ///   - newHere: this folder hasn't finished setup: the account hasn't been used on this Mac (read only the first time
  ///     tips are kept here).
  public init(defaults: UserDefaults, isOn: @escaping @MainActor () -> Bool, newHere: @autoclosure () -> Bool,
              now: Date = Date(), calendar: Calendar = .current) {
    self.defaults = defaults
    self.isOn = isOn
    self.calendar = calendar
    if let data = defaults.data(forKey: Self.defaultsKey), let stored = try? JSONDecoder().decode(Stored.self, from: data) {
      self.stored = stored
      return
    }
    // The first launch that keeps tips here: what was remembered before comes along, seen now.
    var first = Stored()
    let t = now.timeIntervalSince1970
    if defaults.bool(forKey: Self.legacyMiniWindowKey) { first.seen[Tip.miniWindowLinks.rawValue] = t }
    if newHere() { first.arrived = t }
    self.stored = first
    save()
    defaults.removeObject(forKey: Self.legacyMiniWindowKey)
  }

  // MARK: Showing

  /// Whether to show the tip now: Tips is on and it hasn't been seen (since the last reset, or since what it teaches
  /// changed).
  public func shouldShow(_ tip: Tip) -> Bool { isOn() && !isSeen(tip) }

  public func isSeen(_ tip: Tip) -> Bool {
    guard let seen = stored.seen[tip.rawValue] else { return false }
    return seen > shownAgainAfter(tip)
  }

  /// The time a tip's seen time must be past: the last reset (any Mac's, or this Mac's away reset), or when what it
  /// teaches changed.
  private func shownAgainAfter(_ tip: Tip) -> Double {
    max(stored.resetAll ?? -.infinity, stored.resetAway ?? -.infinity, tip.changed ?? -.infinity)
  }

  /// Times a step apart: past the reset a seen time answers, or the seen times a reset undoes.
  static let step = 0.001

  /// The tip was shown (or dismissed, for one that stays until then): seen now, and at least just past the reset it
  /// answers.
  public func markSeen(_ tip: Tip, now: Date = Date()) {
    stored.seen[tip.rawValue] = max(now.timeIntervalSince1970, shownAgainAfter(tip) + Self.step, stored.seen[tip.rawValue] ?? -.infinity)
  }

  /// "Reset tips": every tip shows again, on every Mac. Now, and at least just past every tip seen.
  public func resetAll(now: Date = Date()) {
    let lastSeen = stored.seen.values.max() ?? -.infinity
    stored.resetAll = max(now.timeIntervalSince1970, lastSeen + Self.step, stored.resetAll ?? -.infinity)
  }

  /// Whether `noteActive` would do nothing now: today's use is already noted. Its own first check, for callers that
  /// make it before working out whether an event was the person's.
  public func activeNotedToday(now: Date = Date()) -> Bool { now.timeIntervalSince1970 < activeDayEnd }

  /// The person used Dew on this Mac (a key, a click or a scroll): noted once a day (the first use of the day), so the
  /// account's other Macs know. Called on every such event: until the day ends it's one comparison.
  public func noteActive(now: Date = Date()) {
    let t = now.timeIntervalSince1970
    guard t >= activeDayEnd else { return }
    activeDayEnd = calendar.dateInterval(of: .day, for: now)?.end.timeIntervalSince1970 ?? t + 60
    if let active = stored.active, active >= t || calendar.isDate(Date(timeIntervalSince1970: active), inSameDayAs: now) { return }
    stored.active = t
  }

  /// E2E: forgets the active day noted here, so a test can see the next use note it.
  public func forgetActiveDayForTesting() {
    stored.active = nil
    activeDayEnd = -.infinity
  }

  // MARK: Sync

  /// The `tips` record's fields from the other Macs: each time takes the larger of theirs and this Mac's. The first that
  /// comes after the account arrived on this Mac tells whether it had been away (its `active` from before).
  public func applySynced(seen: [String: Double], resetAll: Double?, active: Double?) {
    var next = stored
    for (tip, time) in seen where Tip(rawValue: tip) != nil { next.seen[tip] = max(time, next.seen[tip] ?? -.infinity) }
    if let resetAll { next.resetAll = max(resetAll, next.resetAll ?? -.infinity) }
    if let arrived = next.arrived {
      next.arrived = nil
      if let active, arrived - active >= Self.awaySeconds { next.resetAway = arrived }
    }
    if let active { next.active = max(active, next.active ?? -.infinity) }
    stored = next
  }

  private func save() {
    guard let data = try? JSONEncoder().encode(stored) else { return }
    defaults.set(data, forKey: Self.defaultsKey)
  }
}
