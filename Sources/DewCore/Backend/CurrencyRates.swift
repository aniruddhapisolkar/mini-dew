import Foundation
import Observation

/// Currency rates for Lazy Search's conversions on the Mac: the table Dew's
/// server keeps from the European Central Bank (`GET /v1/rates`). Only this fixed table is
/// fetched; nothing the person types leaves the Mac, and the conversion happens here.
public struct CurrencyRates: Codable, Equatable, Sendable {
  /// Who the rates are from (`ecb`), and their name and page.
  public var source: String
  public var sourceName: String
  public var sourceURL: String?
  /// The working day they're for, as the source dates them (YYYY-MM-DD).
  public var date: String
  /// What `rates` are per one of: EUR.
  public var base: String
  public var rates: [String: Double]
  /// When the server fetched them (milliseconds since 1970).
  public var fetchedAt: Double
  /// The currencies the ECB lacks, against the euro, apart from `rates` so an app from before them never credits
  /// the ECB for them: each one's source (`currencySources`, a key of `sources`) and that source's own day
  /// (`sourceTables`), for conversions within it.
  public var extraRates: [String: Double]?
  public var currencySources: [String: String]?
  public var sources: [String: Source]?
  public var sourceTables: [String: Table]?

  /// Where a currency's rate is from, cited as "Converted with rates from <name>" with its day. `cadence`: "daily", "monthly" (good 40
  /// days) or "fixed" (a peg, its day the ECB's); `viaEcb`: its euro rate goes through the ECB's.
  public struct Source: Codable, Equatable, Sendable {
    public var name: String
    public var url: String?
    public var date: String
    public var cadence: String?
    public var viaEcb: Bool?
    /// A statement its license asks to go with it (HMRC's: OGL v3.0's "Contains public sector information…"), and the
    /// license, for wherever a link can show.
    public var notice: String?
    public var licenseURL: String?
    public init(name: String, url: String? = nil, date: String, cadence: String? = nil, viaEcb: Bool? = nil, notice: String? = nil,
                licenseURL: String? = nil) {
      self.name = name; self.url = url; self.date = date; self.cadence = cadence; self.viaEcb = viaEcb; self.notice = notice
      self.licenseURL = licenseURL
    }
  }

  /// A source's own day: `rates[code]` per one `base`.
  public struct Table: Codable, Equatable, Sendable {
    public var base: String
    public var date: String
    public var rates: [String: Double]
    public init(base: String, date: String, rates: [String: Double]) { self.base = base; self.date = date; self.rates = rates }
    func rate(_ code: String) -> Double? { code == base ? 1 : rates[code].flatMap { $0 > 0 ? $0 : nil } }
  }

  public init(source: String, sourceName: String, sourceURL: String? = nil, date: String, base: String, rates: [String: Double],
              fetchedAt: Double, extraRates: [String: Double]? = nil, currencySources: [String: String]? = nil,
              sources: [String: Source]? = nil, sourceTables: [String: Table]? = nil) {
    self.source = source; self.sourceName = sourceName; self.sourceURL = sourceURL; self.date = date; self.base = base
    self.rates = rates; self.fetchedAt = fetchedAt; self.extraRates = extraRates; self.currencySources = currencySources
    self.sources = sources; self.sourceTables = sourceTables
  }

  /// `code`'s source's key and description: its own when it has one, else the table's (the ECB's).
  public func source(of code: String) -> (key: String, source: Source) {
    if let key = currencySources?[code], let source = sources?[key] { return (key, source) }
    return (self.source, ecbSource)
  }

  private var ecbSource: Source { Source(name: sourceName, url: sourceURL, date: date, cadence: "daily", viaEcb: true) }

  /// `amount` of `from` in `to`, and the sources cited for it. Within one source's own day when it has both (HMRC's
  /// month: "rates from Nov 1" is all of it); else through the euro, crediting each side's source, and the ECB whenever
  /// its rates are used (any side but the euro and the pegs to it, and the sources with their own euro rate).
  public func conversion(_ amount: Double, from: String, to: String) -> (value: Double, cited: [(key: String, source: Source)])? {
    let sides = [source(of: from), source(of: to)]
    for side in sides where side.key != source && !Self.isPeg(side.key) {
      if let table = sourceTables?[side.key], let fromRate = table.rate(from), let toRate = table.rate(to) {
        return (amount / fromRate * toRate, [side])
      }
    }
    guard let value = convert(amount, from: from, to: to) else { return nil }
    var cited: [(key: String, source: Source)] = []
    func cite(_ side: (key: String, source: Source)) { if !cited.contains(where: { $0.key == side.key }) { cited.append(side) } }
    for code in [from, to] where code != base { cite(source(of: code)) }
    let usesEcb = [from, to].contains { $0 != base && (source(of: $0).key == source || source(of: $0).source.viaEcb == true) }
    if usesEcb || cited.isEmpty { cite((source, ecbSource)) }
    return (value, cited)
  }

  /// Whether a source is an official peg (its rate doesn't change day to day; its day is the ECB's).
  public static func isPeg(_ key: String) -> Bool { key.hasPrefix("peg:") }

  /// Units of `code` per one `base`: the base itself is 1; nil for a currency the table doesn't have.
  public func rate(_ code: String) -> Double? { code == base ? 1 : (rates[code] ?? extraRates?[code]).flatMap { $0 > 0 ? $0 : nil } }

  /// `amount` of `from` in `to`, through the base (the ECB's rates are all against the euro).
  public func convert(_ amount: Double, from: String, to: String) -> Double? {
    guard let fromRate = rate(from), let toRate = rate(to) else { return nil }
    return amount / fromRate * toRate
  }

  /// The source's short name, for the row: "ECB".
  public var shortName: String { source == "ecb" ? "ECB" : sourceName }

  /// `date` as a day (noon UTC, so it's the same day in every time zone the Mac may be in), nil when it isn't one.
  public var day: Date? { Self.day(date) }

  /// A YYYY-MM-DD day at noon UTC.
  public static func day(_ date: String) -> Date? {
    let parts = date.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    return utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
  }
}

/// The Mac's copy of the rates: fetched at most once a day (a check every hour while Dew runs, the first a little
/// after launch), kept in the Mac's defaults so conversions work offline and right after launch. A failed fetch keeps
/// the last table and tries again at the next check. Signed out too: the table is public.
@MainActor
@Observable
public final class CurrencyRatesStore {
  public private(set) var rates: CurrencyRates?

  @ObservationIgnored private let api: DewAPIClient
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let now: () -> Date
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private let firstLook: TimeInterval
  @ObservationIgnored private let check: TimeInterval

  static let ratesKey = "currency.rates"
  static let fetchedKey = "currency.ratesFetchedAt"
  /// At most one fetch a day.
  public static let interval: TimeInterval = 24 * 60 * 60

  /// `firstLook`: how long after `start` the first look is; `check`: how often it looks again (tests shorten both).
  public init(api: DewAPIClient, defaults: UserDefaults, now: @escaping () -> Date = Date.init, firstLook: TimeInterval = 30,
              check: TimeInterval = 60 * 60) {
    self.api = api
    self.defaults = defaults
    self.now = now
    self.firstLook = firstLook
    self.check = check
    if let data = defaults.data(forKey: Self.ratesKey) { rates = try? JSONDecoder().decode(CurrencyRates.self, from: data) }
  }

  /// When the last fetch that worked was.
  public var lastFetch: Date? {
    let seconds = defaults.double(forKey: Self.fetchedKey)
    return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
  }

  /// A fetch is due: none yet, or the last one that worked is a day old.
  public var isDue: Bool { lastFetch.map { now().timeIntervalSince($0) >= Self.interval } ?? true }

  public func start() {
    loop?.cancel()
    let firstLook = firstLook, check = check
    loop = Task { [weak self] in
      try? await Task.sleep(for: .seconds(firstLook))
      while !Task.isCancelled {
        await self?.refreshIfDue()
        guard let self else { return }
        let wait: TimeInterval
        if check >= 60, let fetched = self.lastFetch {
          let remaining = Self.interval - self.now().timeIntervalSince(fetched)
          wait = remaining > check ? min(remaining, Self.interval) : check
        } else {
          wait = check
        }
        do { try await Task.sleep(for: .seconds(wait)) } catch { return }
      }
    }
  }

  public func stop() {
    loop?.cancel()
    loop = nil
  }

  /// Fetches the table when a fetch is due (or `force`, for tests); true when it got one.
  @discardableResult
  public func refreshIfDue(force: Bool = false) async -> Bool {
    guard force || isDue else { return false }
    guard let fresh = try? await api.currencyRates(), !fresh.rates.isEmpty else { return false }
    rates = fresh
    if let data = try? JSONEncoder().encode(fresh) { defaults.set(data, forKey: Self.ratesKey) }
    defaults.set(now().timeIntervalSince1970, forKey: Self.fetchedKey)
    return true
  }
}

extension DewAPIClient {
  /// `GET /v1/rates`: the day's currency rates (no sign-in, nothing of the person's sent).
  public func currencyRates() async throws -> CurrencyRates {
    try Self.decode(CurrencyRates.self, try await send(request("GET", "/v1/rates")))
  }
}
