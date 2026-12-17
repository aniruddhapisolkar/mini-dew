import Foundation

// Plans and AI credits: what Dew's server says about an account's plan when billing is on for it.
// Billing off (the server's default), `/v1/me` has no `billing` and the app shows nothing of this.

/// A plan's id on the wire.
public enum DewPlanID: String, Codable, Sendable, CaseIterable, Comparable {
  case free, pro, max

  /// Free < Pro < Max: a move up is an upgrade.
  var rank: Int {
    switch self {
    case .free: return 0
    case .pro: return 1
    case .max: return 2
    }
  }

  public static func < (a: DewPlanID, b: DewPlanID) -> Bool { a.rank < b.rank }

  /// The plan's name when the server's list hasn't come yet.
  public var name: String {
    switch self {
    case .free: return "Free"
    case .pro: return "Pro"
    case .max: return "Max"
    }
  }
}

/// How a paid plan is billed.
public enum DewBillingInterval: String, Codable, Sendable, CaseIterable {
  case month, year
}

/// The server's dates: epoch milliseconds, as everywhere on Dew's wire (`createdAt`); null when there's nothing to show.
enum DewBillingDate {
  static func parse(_ value: Any?) -> Date? {
    switch value {
    case let ms as Double: return Date(timeIntervalSince1970: ms / 1000)
    case let ms as Int: return Date(timeIntervalSince1970: Double(ms) / 1000)
    case let ms as NSNumber: return Date(timeIntervalSince1970: ms.doubleValue / 1000)
    default: return nil
    }
  }

  static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
    ((try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil).map { Date(timeIntervalSince1970: $0 / 1000) }
  }

  static func encode<K: CodingKey>(_ date: Date?, _ c: inout KeyedEncodingContainer<K>, _ key: K) throws {
    try c.encodeIfPresent(date.map { ($0.timeIntervalSince1970 * 1000).rounded() }, forKey: key)
  }
}

/// The account's credits: `left` is the plan's credits left plus bought ones (whole credits, rounded down).
public struct DewCredits: Codable, Sendable, Equatable {
  public var left: Int
  /// What the plan gives each month.
  public var monthly: Int
  /// Bought credits still there (counted in `left`; they never expire).
  public var bought: Int
  /// When the plan's credits come back.
  public var resetsAt: Date?
  /// No limit (the server's `credits.unlimited`): never out, never low; Plan & usage says
  /// "Unlimited" in place of the counts.
  public var unlimited: Bool

  public init(left: Int, monthly: Int, bought: Int = 0, resetsAt: Date? = nil, unlimited: Bool = false) {
    self.left = left
    self.monthly = monthly
    self.bought = bought
    self.resetsAt = resetsAt
    self.unlimited = unlimited
  }

  enum CodingKeys: String, CodingKey { case left, monthly, bought, resetsAt, unlimited }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    left = Int((try c.decode(Double.self, forKey: .left)).rounded(.down))
    monthly = Int((try c.decode(Double.self, forKey: .monthly)).rounded(.down))
    bought = Int(((try? c.decodeIfPresent(Double.self, forKey: .bought)) ?? nil ?? 0).rounded(.down))
    resetsAt = DewBillingDate.decode(c, .resetsAt)
    unlimited = (try? c.decodeIfPresent(Bool.self, forKey: .unlimited)) ?? nil ?? false
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(left, forKey: .left)
    try c.encode(monthly, forKey: .monthly)
    try c.encode(bought, forKey: .bought)
    try DewBillingDate.encode(resetsAt, &c, .resetsAt)
    try c.encode(unlimited, forKey: .unlimited)
  }

  /// The plan's own credits left (bought ones aside).
  public var planLeft: Int { max(0, left - max(0, bought)) }

  /// None left: Dew's models stop until they come back, more are bought, or the plan changes.
  public var isOut: Bool { !unlimited && left <= 0 }

  /// Under a fifth of a month's credits left, not none (the quiet warning's threshold).
  public var isLow: Bool { !unlimited && !isOut && monthly > 0 && Double(left) < Double(monthly) * Self.lowShare }

  /// The quiet warning shows under this share of the month's credits.
  public static let lowShare = 0.2

  /// The plan's credits left as a share of the month's, 0–1 (the meter).
  public var planShareLeft: Double {
    guard monthly > 0 else { return 0 }
    return min(1, max(0, Double(planLeft) / Double(monthly)))
  }
}

/// Free's daily ceiling (`daily` in the billing object): `left` of `limit` credits today (UTC). Null on paid plans and while
/// bought credits are left.
public struct DewDailyCredits: Codable, Sendable, Equatable {
  public var limit: Int
  public var left: Int

  public init(limit: Int, left: Int) {
    self.limit = limit
    self.left = left
  }

  enum CodingKeys: String, CodingKey { case limit, left }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    limit = Int((try c.decode(Double.self, forKey: .limit)).rounded(.down))
    left = Int((try c.decode(Double.self, forKey: .left)).rounded(.down))
  }
}

/// A plan change that takes effect at the period's end (a downgrade, or a cancel to Free).
public struct DewScheduledPlan: Codable, Sendable, Equatable {
  public var plan: DewPlanID
  public var interval: DewBillingInterval?
  public var at: Date?

  public init(plan: DewPlanID, interval: DewBillingInterval? = nil, at: Date? = nil) {
    self.plan = plan
    self.interval = interval
    self.at = at
  }

  enum CodingKeys: String, CodingKey { case plan, interval, at }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    plan = try c.decode(DewPlanID.self, forKey: .plan)
    interval = (try? c.decodeIfPresent(DewBillingInterval.self, forKey: .interval)) ?? nil
    at = DewBillingDate.decode(c, .at)
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(plan, forKey: .plan)
    try c.encodeIfPresent(interval, forKey: .interval)
    try DewBillingDate.encode(at, &c, .at)
  }
}

/// `billing` in `GET /v1/me` (and the top of `GET /v1/billing`).
public struct DewBilling: Codable, Sendable, Equatable {
  public var plan: DewPlanID
  /// Nil on Free.
  public var interval: DewBillingInterval?
  public var credits: DewCredits
  /// When a paid plan renews (nil on Free, or while it's canceling).
  public var renewsAt: Date?
  /// When a canceled or downgraded plan ends (the plan stays until then).
  public var cancelsAt: Date?
  /// What it moves to then (a cancel to Free may say only `cancelsAt`).
  public var scheduled: DewScheduledPlan?
  /// Free's daily ceiling today; nil on paid plans and while bought credits are left.
  public var daily: DewDailyCredits?

  public init(plan: DewPlanID, interval: DewBillingInterval? = nil, credits: DewCredits, renewsAt: Date? = nil, cancelsAt: Date? = nil,
              scheduled: DewScheduledPlan? = nil, daily: DewDailyCredits? = nil) {
    self.plan = plan
    self.interval = interval
    self.credits = credits
    self.renewsAt = renewsAt
    self.cancelsAt = cancelsAt
    self.scheduled = scheduled
    self.daily = daily
  }

  enum CodingKeys: String, CodingKey { case plan, interval, credits, renewsAt, cancelsAt, scheduled, daily }

  /// The plan it moves to at the period's end, and when: `scheduled`, else Free on `cancelsAt`.
  public var nextPlan: DewScheduledPlan? {
    if let scheduled, scheduled.plan != plan || scheduled.interval != interval { return DewScheduledPlan(plan: scheduled.plan, interval: scheduled.interval, at: scheduled.at ?? cancelsAt) }
    if let cancelsAt, plan != .free { return DewScheduledPlan(plan: .free, at: cancelsAt) }
    return nil
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    plan = try c.decode(DewPlanID.self, forKey: .plan)
    interval = (try? c.decodeIfPresent(DewBillingInterval.self, forKey: .interval)) ?? nil
    credits = try c.decode(DewCredits.self, forKey: .credits)
    renewsAt = DewBillingDate.decode(c, .renewsAt)
    cancelsAt = DewBillingDate.decode(c, .cancelsAt)
    scheduled = (try? c.decodeIfPresent(DewScheduledPlan.self, forKey: .scheduled)) ?? nil
    daily = (try? c.decodeIfPresent(DewDailyCredits.self, forKey: .daily)) ?? nil
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(plan, forKey: .plan)
    try c.encodeIfPresent(interval, forKey: .interval)
    try c.encode(credits, forKey: .credits)
    try DewBillingDate.encode(renewsAt, &c, .renewsAt)
    try DewBillingDate.encode(cancelsAt, &c, .cancelsAt)
    try c.encodeIfPresent(scheduled, forKey: .scheduled)
    try c.encodeIfPresent(daily, forKey: .daily)
  }
}

/// Auto top-up (`autoTopUp` in `GET /v1/billing`): buy `credits` when under `below` credits, at most `monthlyMax` times a
/// month.
public struct DewAutoTopUp: Codable, Sendable, Equatable {
  public var on: Bool
  public var below: Int
  public var credits: Int
  public var monthlyMax: Int

  public init(on: Bool = false, below: Int = 200, credits: Int = 2000, monthlyMax: Int = 3) {
    self.on = on
    self.below = below
    self.credits = credits
    self.monthlyMax = monthlyMax
  }
}

/// The server's 402 `out_of_credits`: the account's plan, and when its credits come back.
public struct DewOutOfCredits: Equatable, Sendable {
  public var plan: DewPlanID?
  public var resetsAt: Date?
  public var message: String?

  public init(plan: DewPlanID? = nil, resetsAt: Date? = nil, message: String? = nil) {
    self.plan = plan
    self.resetsAt = resetsAt
    self.message = message
  }

  /// Max has no plan above it: Buy credits is the only way on.
  public var canUpgrade: Bool { plan != .max }
}

/// The server's 402 `plan_required`: the model (`model`, a catalog id) is on `plan` and up.
public struct DewPlanRequired: Equatable, Sendable {
  public var model: String?
  public var plan: DewPlanID?
  public var message: String?

  public init(model: String? = nil, plan: DewPlanID? = nil, message: String? = nil) {
    self.model = model
    self.plan = plan
    self.message = message
  }
}
