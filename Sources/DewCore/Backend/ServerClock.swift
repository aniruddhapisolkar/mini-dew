import Foundation
import os

/// The Mac's clock against Dew's server, from the `Date` header of the server's answers: the certificate card says the
/// clock is wrong when it is (Chromium's own clock check, which asked Google, is off). Nothing is asked for this: a
/// reading comes with answers Dew gets anyway, and there is none until the first one (signed out with no call yet,
/// offline, early in a launch).
public final class ServerClock: @unchecked Sendable {
  public static let shared = ServerClock()

  /// Which way the Mac's clock is off.
  public enum Skew: Equatable, Sendable {
    case ahead, behind
  }

  /// How far off the clock may be before the card says so, on top of the reading's own uncertainty (Chrome's margin
  /// for its network time).
  public static let margin: TimeInterval = 5 * 60

  private struct Reading {
    /// The server's time when the answer arrived (best guess), and how far off that guess may be.
    let serverTime: Date
    let uncertainty: TimeInterval
    /// `monotonic` when the answer arrived.
    let arrived: UInt64
  }

  private let reading = OSAllocatedUnfairLock<Reading?>(initialState: nil)
  private let now: @Sendable () -> Date
  private let monotonic: @Sendable () -> UInt64

  /// `monotonic`: nanoseconds that keep counting while the Mac sleeps and don't move when its clock is set
  /// (`CLOCK_MONOTONIC`), so a reading stays good after a sleep or a clock change.
  init(now: @escaping @Sendable () -> Date = { Date() },
       monotonic: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC) }) {
    self.now = now
    self.monotonic = monotonic
  }

  /// Now on the monotonic clock: taken before a request goes out.
  public func mark() -> UInt64 { monotonic() }

  /// An answer from the server, asked at `sent` (`mark()`). Only an answer made for this request counts: one a cache
  /// may have kept (an `Age` header, or `Cache-Control` allowing it to be kept, as the rates' hour at the edge) would
  /// make the clock look ahead by the time it was kept.
  public func record(_ response: HTTPURLResponse, sent: UInt64) {
    let arrived = monotonic()
    guard response.value(forHTTPHeaderField: "Age") == nil else { return }
    if let cache = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased(),
       cache.contains("max-age") || cache.contains("public") || cache.contains("immutable") {
      return
    }
    guard let header = response.value(forHTTPHeaderField: "Date"), let date = Self.parse(header) else { return }
    record(date: date, sent: sent, arrived: arrived)
  }

  /// The server wrote `date` (whole seconds) somewhere between `sent` and `arrived`: at arrival its clock read between
  /// `date` and `date` + 1 s + the round trip.
  func record(date: Date, sent: UInt64, arrived: UInt64) {
    let roundTrip = TimeInterval(arrived &- sent) / 1e9
    guard roundTrip >= 0, roundTrip < 60 else { return }
    let spread = (1 + roundTrip) / 2
    reading.withLock { $0 = Reading(serverTime: date.addingTimeInterval(spread), uncertainty: spread, arrived: arrived) }
  }

  /// Tests and UI scenarios: a reading as if the server's clock were `serverOffset` seconds from the Mac's, or none.
  public func setReadingForTesting(serverOffset: TimeInterval?) {
    guard let serverOffset else { return reading.withLock { $0 = nil } }
    let at = monotonic()
    record(date: now().addingTimeInterval(serverOffset), sent: at, arrived: at)
  }

  /// Which way the Mac's clock is off by more than `margin`, or nil: right, or no reading yet.
  public func skew() -> Skew? {
    guard let r = reading.withLock({ $0 }) else { return nil }
    let elapsed = TimeInterval(monotonic() &- r.arrived) / 1e9
    let serverNow = r.serverTime.addingTimeInterval(elapsed)
    let off = now().timeIntervalSince(serverNow)
    let allowed = Self.margin + r.uncertainty
    if off > allowed { return .ahead }
    if off < -allowed { return .behind }
    return nil
  }

  /// HTTP's date format (`Sun, 06 Nov 1994 08:49:37 GMT`).
  static func parse(_ header: String) -> Date? {
    formatter.date(from: header.trimmingCharacters(in: .whitespaces))
  }

  private static let formatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "GMT")
    f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return f
  }()
}
