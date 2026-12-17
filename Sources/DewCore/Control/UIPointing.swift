import Foundation

/// What agents point out in Dew's own UI (`dew point --ui`, Dew Agent's `point` with `ui`): a box on one control, with a
/// short label or a note, for a short while. Which are up and until when is
/// `UIPointBook`'s; drawing them is `UIPointPlayer`'s, with the guide player's box and card.
public enum UIPointing {
  /// Shorter than a page's 120 s: a box on Dew's own chrome gets in the way sooner.
  public static let defaultLife: TimeInterval = 30
  public static let longestLife: TimeInterval = 120
  public static let shortestLife: TimeInterval = 5
  /// Up in one window at once, every agent's together: one window can't be papered over.
  public static let perWindow = 3

  /// `--for`: seconds, 5 to 120.
  public static func life(_ text: String?) -> Result<TimeInterval, AgentPointing.TextProblem> {
    guard let text else { return .success(defaultLife) }
    guard let seconds = Double(text), seconds.isFinite, seconds >= shortestLife, seconds <= longestLife else {
      return .failure(AgentPointing.TextProblem(description: "--for needs seconds, \(Int(shortestLife)) to \(Int(longestLife))"))
    }
    return .success(seconds)
  }

  /// The color an agent's point is drawn in over Dew's own chrome: its own, never Dew's accent (an agent with none gets
  /// amaranth), and never one that passes for Dew Agent's (hexflame is nearly Dew Agent's fig: amaranth instead). Dew Agent's own
  /// points are Dew Agent's color (`AgentPresence.color`).
  public static func color(_ own: AgentColor?) -> AgentColor {
    guard let own, own != .hexflame else { return .amaranth }
    return own
  }

  /// The name on an agent's card: its own, unless that would pass for Dew's ("Dew", "Dew Help", "Dew Agent", "Help"), which
  /// only Dew Agent's own points may say. Those, and a blank one, read "An agent".
  public static func shownName(_ name: String, isDewAgent: Bool) -> String {
    if isDewAgent { return name }
    let words = name.lowercased().split { !$0.isLetter }.map(String.init)
    if words.isEmpty || words.contains(where: { dewsOwnNames.contains($0) }) { return "An agent" }
    return name
  }

  /// Words in an agent's name that read as Dew's own.
  public static let dewsOwnNames: Set<String> = ["dew", "dews", "help", "helper"]
}

/// The UI points that are up: at most one per agent (a new one replaces it, in whatever window), `UIPointing.perWindow`
/// in a window. Unit tested; the app keeps one (`UIPointPlayer`).
public struct UIPointBook<Key: Hashable, Window: Hashable> {
  public struct Entry {
    public let key: Key
    public let window: Window
    /// The anchor, filled in (`tabRow.lock.<page>`).
    public let anchor: String
    /// The tag's label, or the note.
    public let text: String?
    public let note: Bool
    public let until: Date

    public init(key: Key, window: Window, anchor: String, text: String?, note: Bool, until: Date) {
      self.key = key
      self.window = window
      self.anchor = anchor
      self.text = text
      self.note = note
      self.until = until
    }
  }

  public enum Put: Equatable {
    case placed(replaced: Bool)
    /// `UIPointing.perWindow` others are up in that window.
    case full
  }

  public private(set) var entries: [Entry] = []

  public init() {}

  /// Puts `entry` up in place of its agent's one, unless its window is full of others'.
  public mutating func put(_ entry: Entry) -> Put {
    let others = entries.filter { $0.key != entry.key }
    guard others.filter({ $0.window == entry.window }).count < UIPointing.perWindow else { return .full }
    let replaced = others.count < entries.count
    entries = others + [entry]
    return .placed(replaced: replaced)
  }

  public func entry(of key: Key) -> Entry? { entries.first { $0.key == key } }

  /// Takes down the ones `keys` put up; answers how many.
  @discardableResult
  public mutating func clear(_ keys: Set<Key>) -> Int {
    let before = entries.count
    entries.removeAll { keys.contains($0.key) }
    return before - entries.count
  }

  @discardableResult
  public mutating func clear(window: Window) -> Int {
    let before = entries.count
    entries.removeAll { $0.window == window }
    return before - entries.count
  }

  public mutating func remove(where shouldRemove: (Entry) -> Bool) { entries.removeAll(where: shouldRemove) }

  /// Takes down the ones whose time is up; answers whether any went.
  @discardableResult
  public mutating func expire(now: Date = Date()) -> Bool {
    let before = entries.count
    entries.removeAll { $0.until <= now }
    return entries.count != before
  }
}
