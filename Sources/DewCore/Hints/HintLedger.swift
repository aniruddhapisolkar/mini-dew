import Foundation

/// Why a hint won't show again.
public enum HintRetirement: String, Codable, Sendable {
  /// The person did what it teaches.
  case mastered
  case gotIt
  /// "Later" three times.
  case later
  /// Left alone three times, from when hints timed out: kept so older ledgers read the same.
  case unread
}

/// What happened to one hint.
public struct HintRecord: Codable, Equatable, Sendable {
  public var shows = 0
  public var lastShown: Date?
  public var laters = 0
  /// Times it was hidden by its moment passing after it was seen (it never retires a hint).
  public var hides = 0
  /// Not before this ("Later", or after it was hidden).
  public var notBefore: Date?
  public var retired: HintRetirement?
  public var retiredAt: Date?
  // Per-command hints only:
  /// When the person had a chance to use the key and didn't (the last week's).
  public var chances: [Date] = []
  /// Times the command was run by its key.
  public var keyUses = 0

  public init() {}
}

public struct TourState: Codable, Equatable, Sendable {
  public enum Status: String, Codable, Sendable { case notStarted, active, completed, skipped }
  public var status: Status = .notStarted
  public var step: TourStep?
  public var cohort: TourCohort?
  /// Launches since the step last moved on: the tour comes back once, then gives up.
  public var launchesWithoutProgress = 0
  /// Tour steps the person actually performed themselves (not skipped, left out, or watched via Show me).
  public var practiced: [TourStep] = []

  public init() {}
  public var isActive: Bool { status == .active }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .notStarted
    step = try c.decodeIfPresent(TourStep.self, forKey: .step)
    cohort = try c.decodeIfPresent(TourCohort.self, forKey: .cohort)
    launchesWithoutProgress = try c.decodeIfPresent(Int.self, forKey: .launchesWithoutProgress) ?? 0
    // Legacy ledgers written before `practiced` existed: a completed tour counts all steps as practiced so existing
    // finishers aren't re-taught; any other status starts empty.
    if let decoded = try c.decodeIfPresent([TourStep].self, forKey: .practiced) {
      practiced = decoded
    } else {
      practiced = status == .completed ? TourStep.allCases : []
    }
  }
}

/// Counts for whoever wants to know whether Tips work. They stay on this Mac: nothing sends them.
public struct HintStats: Codable, Equatable, Sendable {
  public var toursStarted = 0
  public var toursCompleted = 0
  /// Tours skipped, by the step they were on.
  public var toursSkippedAt: [String: Int] = [:]
  /// Per hint: "shown", "gotIt", "later", "unread", "withdrawn", "masteredAfterShown", "masteredUnshown".
  public var outcomes: [String: [String: Int]] = [:]

  public init() {}

  mutating func count(_ hint: String, _ outcome: String) {
    outcomes[hint, default: [:]][outcome, default: 0] += 1
  }
}

/// What Tips remember: who learned what, and how often they've been shown something. Local to this profile on this Mac
/// (`<user data>/hints.json`), never synced. It holds counts and times only: no address, title or text of a page.
public struct HintLedger: Codable, Equatable, Sendable {
  public static let currentSchema = 1
  public var schema = HintLedger.currentSchema

  /// Setup is done (or the profile is older than Tips): hints may show.
  public var setupFinished = false
  public var tour = TourState()
  /// By `HintID`.
  public var records: [String: HintRecord] = [:]
  /// Per-command hints, by "<hint id>:<command id>".
  public var shortcuts: [String: HintRecord] = [:]

  // Counts, by `HintSignal`.
  public var totals: [String: Int] = [:]
  /// The last times each happened (a fortnight's, 50 at most).
  public var recent: [String: [Date]] = [:]
  public var sessionCounts: [String: Int] = [:]
  /// Commands run by their keys (40 at most): how many shortcuts the person knows.
  public var keyCommands: [String] = []

  // Time.
  /// Seconds of use: the time between two things the person did, when it's five minutes or less.
  public var activeSeconds: Double = 0
  public var lastEventAt: Date?
  public var sessionStartedAt: Date?
  public var sessions = 0
  public var activeDays = 0
  public var lastActiveDay: String?

  // Pacing.
  /// When hints showed (the last week's).
  public var impressions: [Date] = []
  /// `activeSeconds` when the last one showed.
  public var lastImpressionActive: Double?
  /// `activeSeconds` when the tour ended (or setup, without one).
  public var tourEndedActive: Double?
  /// 0…4: each step doubles the time between hints.
  public var backoff = 0
  /// Hints in a row that nobody read.
  public var unreadStreak = 0

  public var stats = HintStats()

  public init() {}

  // A ledger written by an older build may lack keys a newer one added: everything but the schema has a default.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
    setupFinished = try c.decodeIfPresent(Bool.self, forKey: .setupFinished) ?? false
    tour = try c.decodeIfPresent(TourState.self, forKey: .tour) ?? TourState()
    records = try c.decodeIfPresent([String: HintRecord].self, forKey: .records) ?? [:]
    shortcuts = try c.decodeIfPresent([String: HintRecord].self, forKey: .shortcuts) ?? [:]
    totals = try c.decodeIfPresent([String: Int].self, forKey: .totals) ?? [:]
    recent = try c.decodeIfPresent([String: [Date]].self, forKey: .recent) ?? [:]
    sessionCounts = try c.decodeIfPresent([String: Int].self, forKey: .sessionCounts) ?? [:]
    keyCommands = try c.decodeIfPresent([String].self, forKey: .keyCommands) ?? []
    activeSeconds = try c.decodeIfPresent(Double.self, forKey: .activeSeconds) ?? 0
    lastEventAt = try c.decodeIfPresent(Date.self, forKey: .lastEventAt)
    sessionStartedAt = try c.decodeIfPresent(Date.self, forKey: .sessionStartedAt)
    sessions = try c.decodeIfPresent(Int.self, forKey: .sessions) ?? 0
    activeDays = try c.decodeIfPresent(Int.self, forKey: .activeDays) ?? 0
    lastActiveDay = try c.decodeIfPresent(String.self, forKey: .lastActiveDay)
    impressions = try c.decodeIfPresent([Date].self, forKey: .impressions) ?? []
    lastImpressionActive = try c.decodeIfPresent(Double.self, forKey: .lastImpressionActive)
    tourEndedActive = try c.decodeIfPresent(Double.self, forKey: .tourEndedActive)
    backoff = try c.decodeIfPresent(Int.self, forKey: .backoff) ?? 0
    unreadStreak = try c.decodeIfPresent(Int.self, forKey: .unreadStreak) ?? 0
    stats = try c.decodeIfPresent(HintStats.self, forKey: .stats) ?? HintStats()
  }

  /// The ledger without its clock: two that differ only in time passing are the same for saving's sake.
  var withoutClock: HintLedger {
    var copy = self
    copy.activeSeconds = 0
    copy.lastEventAt = nil
    return copy
  }
}

extension HintRecord {
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    shows = try c.decodeIfPresent(Int.self, forKey: .shows) ?? 0
    lastShown = try c.decodeIfPresent(Date.self, forKey: .lastShown)
    laters = try c.decodeIfPresent(Int.self, forKey: .laters) ?? 0
    hides = try c.decodeIfPresent(Int.self, forKey: .hides) ?? 0
    notBefore = try c.decodeIfPresent(Date.self, forKey: .notBefore)
    retired = try c.decodeIfPresent(HintRetirement.self, forKey: .retired)
    retiredAt = try c.decodeIfPresent(Date.self, forKey: .retiredAt)
    chances = try c.decodeIfPresent([Date].self, forKey: .chances) ?? []
    keyUses = try c.decodeIfPresent(Int.self, forKey: .keyUses) ?? 0
  }
}

/// Reads and writes the ledger (`<user data>/hints.json`), like `OnboardingStateStore`.
public struct HintStore: Sendable {
  public let url: URL

  public init(userDataDirectory: URL) {
    url = userDataDirectory.appendingPathComponent("hints.json")
  }

  /// What's on disk.
  public enum Found: Equatable, Sendable {
    /// A ledger this build reads (an empty one when there's no file yet).
    case ledger(HintLedger)
    /// Written by a newer Dew (`schema` past this build's): left alone, for that Dew.
    case newer
    /// Not a ledger (damaged, cut short, unreadable): left alone until the person resets Tips (`replaceUnreadable`).
    case unreadable
  }

  public func find() -> Found {
    guard let data = try? Data(contentsOf: url) else {
      return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .ledger(HintLedger())
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    if let ledger = try? decoder.decode(HintLedger.self, from: data) {
      return ledger.schema <= HintLedger.currentSchema ? .ledger(ledger) : .newer
    }
    // Still JSON with a schema past this build's: a newer Dew's, whose other keys this build can't read.
    struct Version: Decodable { var schema: Int }
    if let version = try? JSONDecoder().decode(Version.self, from: data), version.schema > HintLedger.currentSchema { return .newer }
    return .unreadable
  }

  /// The ledger on disk. None yet: an empty one. One that can't be read, or that a newer Dew wrote: nil, so Tips stay
  /// off and the file is left as it is.
  public func load() -> HintLedger? {
    if case .ledger(let ledger) = find() { return ledger }
    return nil
  }

  /// "Reset tips" on a ledger that can't be read: a fresh one takes its place (nothing in it could be kept anyway), so
  /// Tips can run again. Never a newer Dew's file. Returns the ledger written, or nil when nothing was replaced.
  public func replaceUnreadable(with ledger: HintLedger = HintLedger()) -> HintLedger? {
    guard find() == .unreadable, save(ledger) else { return nil }
    return ledger
  }

  @discardableResult
  public func save(_ ledger: HintLedger) -> Bool {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(ledger) else { return false }
    do {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      return true
    } catch {
      return false
    }
  }
}
