import Foundation
import Observation

/// Suggestions: when Dew sees the person do the same thing again and
/// again, it offers a change: one of its settings, a link rule, later a tweak. What it watches stays on this Mac
/// (`SuggestionLog`: never sent or synced, nothing from incognito, cleared with history). A suggestion is a quiet row
/// (the command bar's empty list, and the site menu for a site's), never a modal: at most one a day, only when the person
/// opens one of those places, none while an agent controls a page. Not now drops it for good; Never drops its kind. One
/// switch (Settings › General › Suggestions) turns them off.

/// Something the person did, as a suggestion counts it: a signal and what it was about (a site, a setting), per day.
public struct SuggestionSignal: Hashable, Sendable, Codable {
  /// What happened ("notification-dismissed", "address-checked", "link-moved").
  public var kind: String
  /// What it was about ("example.com", "linear.app→<workspace id>"), "" when nothing.
  public var subject: String

  public init(_ kind: String, _ subject: String = "") {
    self.kind = kind
    self.subject = subject
  }

  var key: String { subject.isEmpty ? kind : "\(kind)|\(subject)" }

  /// The one place a page's address becomes the site its signals and suggestion ids name: its exact host without "www."
  /// (as site settings match, `PagePreference.normalizedHost`), so docs.google.com never turns into google.com. Every
  /// recorder goes through it, and so does forgetting a site whose pages left history. No port
  /// (example.com:8080 is example.com, as site settings have it). An international name is in punycode, as history keeps
  /// its address: `host()` gives "b%C3%BCcher.example" for https://bücher.example, and a percent-encoded name decodes to
  /// Unicode, so both go through IDNA to "xn--bcher-kva.example".
  public nonisolated static func host(of url: URL?) -> String? {
    guard var host = url?.host(percentEncoded: false)?.lowercased() else { return nil }
    if !host.allSatisfy(\.isASCII) {
      var parts = URLComponents()
      parts.scheme = "https"
      parts.host = host
      host = parts.url?.host(percentEncoded: false) ?? host
    }
    return PagePreference.normalizedHost(host)
  }

  /// The site it's about: a site's signal names its exact host first ("docs.google.com", "docs.google.com>…"); nil for
  /// one about nothing.
  var site: String? { subject.split(separator: ">", maxSplits: 1).first.map(String.init) }
}

/// What Dew saw lately, on this Mac: how many times each signal happened each day, for the last `keptDays` days.
public struct SuggestionLog: Equatable, Sendable, Codable {
  /// How long a day's counts are kept.
  public static let keptDays = 30

  /// Each signal's counts by day (`SuggestionLog.day`).
  var counts: [String: [Int: Int]] = [:]
  var signals: [String: SuggestionSignal] = [:]

  public init() {}

  /// A day as a number: days since 2001-01-01 in this Mac's calendar.
  public static func day(_ date: Date, calendar: Calendar = .current) -> Int {
    let start = calendar.startOfDay(for: date)
    return calendar.dateComponents([.day], from: calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0)), to: start).day ?? 0
  }

  public mutating func record(_ signal: SuggestionSignal, at date: Date = Date()) {
    let today = Self.day(date)
    signals[signal.key] = signal
    counts[signal.key, default: [:]][today, default: 0] += 1
    trim(today: today)
  }

  /// On how many different days it happened in the last `window` days (today included).
  public func days(_ signal: SuggestionSignal, within window: Int = keptDays, at date: Date = Date()) -> Int {
    let today = Self.day(date)
    return counts[signal.key]?.keys.filter { $0 > today - window && $0 <= today }.count ?? 0
  }

  /// How many times it happened in the last `window` days.
  public func times(_ signal: SuggestionSignal, within window: Int = keptDays, at date: Date = Date()) -> Int {
    let today = Self.day(date)
    return counts[signal.key]?.filter { $0.key > today - window && $0.key <= today }.values.reduce(0, +) ?? 0
  }

  /// The signals of one kind seen lately, whatever their subject.
  public func signals(of kind: String) -> [SuggestionSignal] {
    signals.values.filter { $0.kind == kind }.sorted { $0.subject < $1.subject }
  }

  /// Every signal about these sites goes (their last pages left history: `Suggestions.forget(sites:)`).
  mutating func forget(sites: Set<String>) {
    for (key, signal) in signals where signal.site.map(sites.contains) == true {
      signals[key] = nil
      counts[key] = nil
    }
  }

  /// Days older than `keptDays` go, and signals with no day left.
  mutating func trim(today: Int) {
    for (key, days) in counts {
      let kept = days.filter { $0.key > today - Self.keptDays }
      if kept.isEmpty {
        counts[key] = nil
        signals[key] = nil
      } else if kept.count != days.count {
        counts[key] = kept
      }
    }
  }
}

/// A change Dew offers: its words, where it shows, and what taking it does (the app's: `perform`).
public struct Suggestion: Identifiable, Sendable {
  public enum Place: Hashable, Sendable {
    /// The command bar's empty list.
    case commandBar
    /// While a page of this site is in front: the command bar's list, and the top of the site menu.
    case site(String)
  }

  /// Stable for the same offer: once dismissed or taken, it doesn't come back.
  public let id: String
  /// The kind it is ("address-in-title-bar"): Never drops every suggestion of it.
  public let kind: String
  public let title: String
  /// What taking it does, in a few words; nil when the title says it all.
  public let detail: String?
  /// The button: "Show address", "Always open in Work".
  public let actionTitle: String
  public let icon: String
  public let place: Place
  /// Takes it (the app's): makes the change, with its own toast and Undo.
  public let perform: @MainActor @Sendable () -> Void

  public init(id: String, kind: String, title: String, detail: String? = nil, actionTitle: String, icon: String = "sparkles",
              place: Place = .commandBar, perform: @escaping @MainActor @Sendable () -> Void) {
    self.id = id
    self.kind = kind
    self.title = title
    self.detail = detail
    self.actionTitle = actionTitle
    self.icon = icon
    self.place = place
    self.perform = perform
  }
}

/// Makes suggestions of one kind from the log (c2: settings and link rules; c3: tweaks). Asked each time a place opens.
@MainActor
public protocol SuggestionMaker: AnyObject {
  /// The kinds it makes, for Never.
  var kinds: [String] { get }
  /// What it would offer now, best first. The center filters what was dismissed, its kind's Never, and the day's one.
  func suggestions(from log: SuggestionLog, at date: Date) -> [Suggestion]
}

/// What Dew remembers about suggestions on this Mac: what it saw (`log`), what was dismissed or taken, which kinds were
/// turned off with Never, and the one shown today. Saved in the account's folder (`suggestions.json`), never synced.
public struct SuggestionMemory: Equatable, Sendable, Codable {
  public var log = SuggestionLog()
  /// Dismissed with Not now, or taken: never offered again.
  public var done: Set<String> = []
  /// Kinds turned off with Never.
  public var neverKinds: Set<String> = []
  /// The suggestion shown today (`SuggestionLog.day`), so another isn't shown the same day.
  public var shownDay: Int?
  public var shownID: String?
  /// Site suggestions seen already, as the toast (`Suggestions.toast(for:)`) or in their site menu first: no toast after.
  public var toasted: Set<String> = []
  /// The day (`SuggestionLog.day`) a row another Mac wrote last came in by sync: the account has another Mac while that's
  /// within `Suggestions.anotherMacDays` (c2's zoom suggestion). A Mac gone for good, or this one before a reinstall,
  /// ages out.
  public var anotherMacDay: Int?

  public init() {}

  private enum CodingKeys: String, CodingKey { case log, done, neverKinds, shownDay, shownID, toasted, anotherMacDay }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    log = try c.decodeIfPresent(SuggestionLog.self, forKey: .log) ?? SuggestionLog()
    done = try c.decodeIfPresent(Set<String>.self, forKey: .done) ?? []
    neverKinds = try c.decodeIfPresent(Set<String>.self, forKey: .neverKinds) ?? []
    shownDay = try c.decodeIfPresent(Int.self, forKey: .shownDay)
    shownID = try c.decodeIfPresent(String.self, forKey: .shownID)
    toasted = try c.decodeIfPresent(Set<String>.self, forKey: .toasted) ?? []
    anotherMacDay = try c.decodeIfPresent(Int.self, forKey: .anotherMacDay)
  }
}

/// The suggestions in the app: the log the app feeds, the makers, and which one may show where now.
@MainActor
@Observable
public final class Suggestions {
  public private(set) var memory: SuggestionMemory
  @ObservationIgnored private let file: URL?
  @ObservationIgnored private var makers: [SuggestionMaker] = []
  /// Settings › General › Suggestions.
  @ObservationIgnored public var isOn: () -> Bool = { true }
  /// Whether an agent controls a page now: no suggestion then.
  @ObservationIgnored public var agentActing: () -> Bool = { false }
  @ObservationIgnored public var now: () -> Date = { Date() }

  /// Loads saved suggestion memory from disk (safe to run off-main during launch prefetch).
  public nonisolated static func loadMemory(from file: URL) -> SuggestionMemory {
    (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SuggestionMemory.self, from: $0) } ?? SuggestionMemory()
  }

  /// `file`: where the memory is kept (nil: memory only, tests). `preloadedMemory`: already read off-main at launch.
  public init(file: URL?, preloadedMemory: SuggestionMemory? = nil) {
    self.file = file
    memory = preloadedMemory ?? file.map(Self.loadMemory(from:)) ?? SuggestionMemory()
  }

  public func add(_ maker: SuggestionMaker) { makers.append(maker) }
  public func remove(_ maker: SuggestionMaker) { makers.removeAll { $0 === maker } }

  /// Starts over: nothing seen, dismissed or shown (E2E).
  public func reset() {
    memory = SuggestionMemory()
    save()
  }

  /// Something the person did. Never from incognito (the caller doesn't record it).
  public func record(_ signal: SuggestionSignal) {
    memory.log.record(signal, at: now())
    save()
  }

  /// The one suggestion for a place now, if any: suggestions on, no agent acting, not dismissed or taken, its kind not
  /// turned off, and (the day's one) either nothing shown today or this one. Dew's own show in the command bar; a site's
  /// in its site menu, and once as a toast (`toast(for:)`).
  public func offer(at place: Suggestion.Place) -> Suggestion? {
    guard isOn(), !agentActing() else { return nil }
    let today = SuggestionLog.day(now())
    let shownToday = memory.shownDay == today ? memory.shownID : nil
    for maker in makers {
      for s in maker.suggestions(from: memory.log, at: now()) {
        guard !memory.done.contains(s.id), !memory.neverKinds.contains(s.kind) else { continue }
        switch (place, s.place) {
        case (.commandBar, .commandBar): break
        case (.site(let here), .site(let its)) where here == its: break
        default: continue
        }
        if let shownToday, shownToday != s.id { return nil }
        return s
      }
    }
    return nil
  }

  /// The site's suggestion to show as a toast now: offered for the site (one a day, on, no agent), and never toasted
  /// before. The caller picks the calm moment.
  public func toast(for site: String) -> Suggestion? {
    guard let s = offer(at: .site(site)), !memory.toasted.contains(s.id) else { return nil }
    return s
  }

  /// It was shown as a toast: once each, and the day's one.
  public func toasted(_ s: Suggestion) {
    memory.toasted.insert(s.id)
    shown(s)
    save()
  }

  /// It was seen in its site menu: the day's one, and no toast for it after, at the calm moment that may still come
  /// (the menu opened before the toast's moment).
  public func shownInSiteMenu(_ s: Suggestion) {
    guard !memory.toasted.contains(s.id) else { return shown(s) }
    toasted(s)
  }

  /// It was on screen: the day's one.
  public func shown(_ s: Suggestion) {
    let today = SuggestionLog.day(now())
    guard memory.shownDay != today || memory.shownID != s.id else { return }
    memory.shownDay = today
    memory.shownID = s.id
    save()
  }

  /// Takes it: done, it doesn't come back.
  public func take(_ s: Suggestion) {
    memory.done.insert(s.id)
    save()
    // Its kind (Dew's own word for it), never its id, which can hold a site (docs/analytics.md).
    Analytics.capture(.suggestionAnswered(kind: s.kind, answer: "taken"))
    s.perform()
  }

  /// Not now: it doesn't come back.
  public func dismiss(_ s: Suggestion) {
    memory.done.insert(s.id)
    save()
    Analytics.capture(.suggestionAnswered(kind: s.kind, answer: "not_now"))
  }

  /// Never: no suggestion of its kind again.
  public func never(_ s: Suggestion) {
    memory.neverKinds.insert(s.kind)
    memory.done.insert(s.id)
    save()
    Analytics.capture(.suggestionAnswered(kind: s.kind, answer: "never"))
  }

  /// The suggestion `id` if it's on offer (the command bar acts on its row by id).
  private func offered(_ id: String) -> Suggestion? {
    makers.lazy.flatMap { $0.suggestions(from: self.memory.log, at: self.now()) }.first { $0.id == id }
  }

  public func take(id: String) { offered(id).map(take) }
  public func dismiss(id: String) { offered(id).map(dismiss) }
  public func never(id: String) { offered(id).map(never) }

  /// How long another Mac counts after its last row came in.
  public static let anotherMacDays = 30

  /// Whether the account has another Mac now: one was seen in the last `anotherMacDays` days.
  public var hasAnotherMac: Bool {
    guard let day = memory.anotherMacDay else { return false }
    return SuggestionLog.day(now()) - day < Self.anotherMacDays
  }

  /// The account has another Mac (sync saw one), today.
  public func noteAnotherMac() {
    let today = SuggestionLog.day(now())
    guard memory.anotherMacDay != today else { return }
    memory.anotherMacDay = today
    save()
  }

  /// Clear history (here, or synced from another Mac): what Dew saw goes, as history does, and so does every id that names
  /// a site (`link-rule|linear.app|…`, `site-zoom|example.com|…`: what was dismissed, taken or toasted on one). Kept: the
  /// kinds turned off with Never, what was dismissed of Dew's own suggestions, and that one was shown today (the day's
  /// one still holds, without saying which).
  public func clearLog() {
    memory.log = SuggestionLog()
    memory.done = memory.done.filter { !Self.namesASite($0) }
    memory.toasted = []
    if let id = memory.shownID, Self.namesASite(id) { memory.shownID = "cleared" }
    save()
  }

  /// A suggestion id that names what it's about (a site): `kind|subject…`.
  static func namesASite(_ id: String) -> Bool { id.contains("|") }

  /// The site a suggestion id names: its exact host, second (`link-rule|linear.app|…`, `site-zoom|docs.google.com|125`).
  static func site(ofID id: String) -> String? {
    let parts = id.split(separator: "|", omittingEmptySubsequences: false)
    return parts.count > 1 ? String(parts[1]) : nil
  }

  /// Pages left history (History's Remove, Lazy Search's): each site among them with no page left in history loses what
  /// Dew saw of it, as Clear history does for every site (`forget(sites:)`). A site with other pages still in history
  /// keeps its counts. Undo of the removal doesn't bring them back. Removing pages isn't synced, so other Macs keep theirs.
  public func pagesLeftHistory(_ urls: [URL], history: HistoryStore) async {
    let sites = Set(urls.compactMap(SuggestionSignal.host(of:)))
    guard !sites.isEmpty, let gone = try? await history.sitesWithoutHistory(sites), !gone.isEmpty else { return }
    forget(sites: gone)
  }

  /// These sites (exact hosts: a subdomain is a site of its own) are forgotten: their signals and every id naming them
  /// (dismissed, taken, toasted; the day's one becomes "cleared", so one a day still holds). Never choices stay.
  public func forget(sites: Set<String>) {
    let names = { (id: String) in Self.site(ofID: id).map(sites.contains) == true }
    memory.log.forget(sites: sites)
    memory.done = memory.done.filter { !names($0) }
    memory.toasted = memory.toasted.filter { !names($0) }
    if let id = memory.shownID, names(id) { memory.shownID = "cleared" }
    save()
  }

  private func save() {
    guard let file, let data = try? JSONEncoder().encode(memory) else { return }
    try? data.write(to: file, options: .atomic)
  }
}
