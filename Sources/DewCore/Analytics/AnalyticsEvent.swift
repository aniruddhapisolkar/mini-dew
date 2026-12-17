import Foundation

/// A value an analytics event carries: a word from a fixed list, a number or a yes/no. Never text the person typed, an
/// address, a title or a name they gave something (docs/analytics.md, "Never sent").
public enum AnalyticsValue: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
  case string(String)
  case int(Int)
  case bool(Bool)

  public init(stringLiteral value: String) { self = .string(value) }
  public init(integerLiteral value: Int) { self = .int(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }

  /// As JSON takes it.
  var json: Any {
    switch self {
    case .string(let value): return value
    case .int(let value): return value
    case .bool(let value): return value
    }
  }
}

/// One thing Dew tells PostHog (docs/analytics.md has the list and what each carries). Made only by the functions in
/// `AnalyticsEvents.swift`, so the list there is everything that can be sent.
public struct AnalyticsEvent: Sendable, Equatable {
  public let name: String
  public var properties: [String: AnalyticsValue]
  /// What the event says about the person's setup (PostHog's `$set`): the daily "who" snapshot's.
  public var person: [String: AnalyticsValue]
  /// Sent with a private workspace in front too: the app's own life (a launch, the day's use), which says nothing of
  /// what is done there. Everything else is dropped there.
  public var sentInPrivate: Bool
  /// Sent once a day at most, per this word: what repeats all day (scrolling keys, the next page) says who uses it, not
  /// how many times. Nil: sent every time.
  public var oncePerDay: String?
  /// Who did it, when the place that reports it knows better than what runs now (an agent's question to Dew Agent, told as
  /// its run ends). Nil: whoever is acting as it's reported (`AnalyticsClient.actor`).
  public var by: AnalyticsActor?

  init(_ name: String, _ properties: [String: AnalyticsValue] = [:], person: [String: AnalyticsValue] = [:], sentInPrivate: Bool = false,
       oncePerDay: String? = nil, by: AnalyticsActor? = nil) {
    self.name = name
    self.properties = properties
    self.person = person
    self.sentInPrivate = sentInPrivate
    self.oncePerDay = oncePerDay
    self.by = by
  }
}

/// How a command was run (`command_used`'s `source`).
public enum AnalyticsCommandSource: String, Sendable {
  /// Its keys.
  case shortcut
  /// A row picked in Lazy Search.
  case lazySearch = "lazy_search"
  /// The menu bar.
  case menu
  /// A button or another control in the window.
  case button
  /// The `dew` tool: an agent or a script, or Dew Agent (every event's `by` says which).
  case agent
}

/// Who did what an event reports (every event's `by`): the person, an outside agent through the `dew` tool, or Dew Agent.
public enum AnalyticsActor: String, Sendable {
  case person, agent
  /// Dew Agent.
  case dewAgent = "dew_agent"
}
