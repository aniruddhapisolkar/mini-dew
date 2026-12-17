import Foundation

/// One thing that happened, for a report's "Recent problems": a kind, a time, counts, and a site at most. Never a full
/// address, a title or text a page or the person wrote. `note` is Dew's own words (an error's kind), never a message
/// from a page or a server.
public struct JournalEvent: Codable, Sendable, Equatable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    case launched, quit, sleep, wake
    case pageCrashed, pageCrashedAgain, pageNotResponding
    /// A memory clean-up: hidden pages freed (`count` pages, `bytes` freed, `note` the level).
    case memoryRelief
    case updateDownloaded, updateFailed
    case syncError, dewAgentError
    /// One of Dew's own errors (`note`: where).
    case error
    /// The Mac got hot (`count`: the thermal state) or went into Low Power Mode.
    case thermal, lowPower
    /// "Dew is slow right now".
    case slow
    /// The main thread froze (`note`: how long). Not in the sheet's summary of problems.
    case freeze
  }

  public var time: Date
  public var kind: Kind
  public var count: Int?
  public var bytes: UInt64?
  public var site: String?
  public var note: String?

  public init(time: Date = Date(), kind: Kind, count: Int? = nil, bytes: UInt64? = nil, site: String? = nil, note: String? = nil) {
    self.time = time; self.kind = kind; self.count = count; self.bytes = bytes; self.site = site
    self.note = note.map { String($0.prefix(FlightJournal.noteLimit)) }
  }

  enum CodingKeys: String, CodingKey { case time = "t", kind = "k", count = "n", bytes = "b", site = "s", note }

  /// A line of the journal as a report shows it: `14:02:11 Page stopped responding (example.com)`.
  public func line(_ formatter: DateFormatter) -> String {
    var words = [formatter.string(from: time), kind.title]
    var extra: [String] = []
    if let count, kind == .memoryRelief { extra.append("\(count) page\(count == 1 ? "" : "s")") }
    if let bytes, bytes > 0 { extra.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)) }
    if let site { extra.append(site) }
    if let note { extra.append(note) }
    if !extra.isEmpty { words.append("(\(extra.joined(separator: ", ")))") }
    return words.joined(separator: " ")
  }
}

extension JournalEvent.Kind {
  public var title: String {
    switch self {
    case .launched: return "Dew opened"
    case .quit: return "Dew quit"
    case .sleep: return "The Mac went to sleep"
    case .wake: return "The Mac woke"
    case .pageCrashed: return "A page crashed"
    case .pageCrashedAgain: return "A page crashed again"
    case .pageNotResponding: return "A page stopped responding"
    case .memoryRelief: return "Memory clean-up"
    case .updateDownloaded: return "Update downloaded"
    case .updateFailed: return "Update check failed"
    case .syncError: return "Sync problem"
    case .dewAgentError: return "Dew Agent problem"
    case .error: return "Dew error"
    case .thermal: return "The Mac got hot"
    case .lowPower: return "Low Power Mode"
    case .slow: return "Dew was slow"
    case .freeze: return "Dew froze"
    }
  }
}

/// The journal: the last 2,000 events, kept with the samples (`FlightRecorder`). One for the process, so any part of
/// Dew can note something without being handed it.
public final class FlightJournal: @unchecked Sendable {
  public static let shared = FlightJournal()
  public static let capacity = 2_000
  public static let noteLimit = 80

  private let lock = NSLock()
  private var ring: [JournalEvent] = []
  /// Off (`--no-flight-recorder`): nothing is noted, so no account's sites are kept or offered.
  public let records: Bool

  public init(records: Bool = FlightRecorder.isEnabled) {
    self.records = records
  }

  public func note(_ kind: JournalEvent.Kind, count: Int? = nil, bytes: UInt64? = nil, site: String? = nil, note: String? = nil,
                   at time: Date = Date()) {
    add(JournalEvent(time: time, kind: kind, count: count, bytes: bytes, site: site, note: note))
  }

  public func add(_ event: JournalEvent) {
    guard records else { return }
    lock.lock(); defer { lock.unlock() }
    ring.append(event)
    if ring.count > Self.capacity { ring.removeFirst(ring.count - Self.capacity) }
  }

  public func events(since: Date = .distantPast) -> [JournalEvent] {
    lock.lock(); defer { lock.unlock() }
    return ring.filter { $0.time >= since }
  }

  /// Earlier runs' events (from the file) before this run's, oldest first, within the capacity.
  public func restore(_ earlier: [JournalEvent]) {
    guard records else { return }
    lock.lock(); defer { lock.unlock() }
    let firstNow = ring.first?.time ?? .distantFuture
    ring = (earlier.filter { $0.time < firstNow } + ring).suffix(Self.capacity)
  }

  public func removeAll() {
    lock.lock(); defer { lock.unlock() }
    ring = []
  }

  /// A page's site as the journal keeps it: the host without `www.`, nothing else of the address.
  public static func site(of url: URL?) -> String? {
    guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          var host = url.host?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("www.") { host.removeFirst(4) }
    return host
  }

  /// "2 pages stopped responding, 1 memory clean-up": what went wrong among `events`, most frequent first.
  public static func problems(in events: [JournalEvent]) -> [String] {
    let kinds: [(JournalEvent.Kind, String, String)] = [
      (.pageCrashed, "page crashed", "pages crashed"),
      (.pageCrashedAgain, "page crashed again", "pages crashed again"),
      (.pageNotResponding, "page stopped responding", "pages stopped responding"),
      (.memoryRelief, "memory clean-up", "memory clean-ups"),
      (.updateFailed, "update check failed", "update checks failed"),
      (.syncError, "sync problem", "sync problems"),
      (.dewAgentError, "Dew Agent problem", "Dew Agent problems"),
      (.error, "Dew error", "Dew errors"),
      (.thermal, "time the Mac got hot", "times the Mac got hot"),
    ]
    return kinds.compactMap { kind, one, many -> (Int, String)? in
      let n = events.filter { $0.kind == kind }.count
      return n == 0 ? nil : (n, "\(n) \(n == 1 ? one : many)")
    }
    .sorted { $0.0 > $1.0 }
    .map(\.1)
  }
}
