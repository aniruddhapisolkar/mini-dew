import Foundation

/// Times of `log show --style compact` lines ("2026-11-13 23:08:48.261 Df WindowServer…"), in whole milliseconds since
/// 1970, for comparing them with a moment the caller took (the ui click specs' WindowServer keyboard check). The log
/// cuts its times to the millisecond, so a `Date` taken in the same millisecond as a line is compared rounded down, or
/// the line reads as before it.
public struct LogLineTime {
  private let stamp: DateFormatter

  public init() {
    stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
  }

  /// The line's time, or nil when it doesn't start with one (a message's later lines).
  public func milliseconds(ofLine line: some StringProtocol) -> Int? {
    stamp.date(from: String(line.prefix(23))).map { Self.milliseconds($0, rounding: .toNearestOrAwayFromZero) }
  }

  /// `date` in whole milliseconds: `.down` for a moment lines are compared with, `.toNearestOrAwayFromZero` for a
  /// parsed line's time (which the formatter may give a hair under its millisecond).
  public static func milliseconds(_ date: Date, rounding: FloatingPointRoundingRule) -> Int {
    Int((date.timeIntervalSince1970 * 1000).rounded(rounding))
  }
}
