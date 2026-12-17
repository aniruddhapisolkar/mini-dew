import Foundation

/// When Dew offers to allow third-party cookies on a site.
///
/// A frame of the page asked for its cookies (`requestStorageAccess()`) and the engine refused without a prompt, not
/// because the person blocked that frame's site. Google's old sign-in frame asks on every page load, so a refusal alone
/// says nothing. It counts when either a pop-up this page opened closed within the last 60 s (a sign-in that just
/// failed), or the person reloaded the page twice within 30 s after an earlier refusal on it (Chrome's own breakage
/// signal). At most once per site a day.
public struct ThirdPartyCookieNudge: Sendable {
  public enum Trigger: Sendable, Equatable {
    /// Right after a pop-up of the page closed: "Sign-in may need third-party cookies", "on <site>".
    case afterPopup
    /// After two quick reloads: "This page may need third-party cookies", "on <site>".
    case afterReloads
  }

  public static let popupWindow: TimeInterval = 60
  public static let reloadWindow: TimeInterval = 30
  public static let quietPeriod: TimeInterval = 86_400

  private var popupClosedAt: [UUID: Date] = [:]
  private var reloadsAt: [UUID: [Date]] = [:]
  private var firstRefusalAt: [UUID: Date] = [:]
  /// The site each page's refusals were on: a refusal on another site starts the page over (another site's document).
  private var siteOf: [UUID: String] = [:]
  /// When the nudge last showed for each site (schemeful site, "https://fancode.com").
  public private(set) var shownAt: [String: Date]

  public init(shownAt: [String: Date] = [:]) { self.shownAt = shownAt }

  /// A pop-up `page` opened closed.
  public mutating func popupClosed(page: UUID, at now: Date) { popupClosedAt[page] = now }

  /// The person reloaded `page`.
  public mutating func reloaded(page: UUID, at now: Date) {
    reloadsAt[page] = (reloadsAt[page] ?? []).filter { now.timeIntervalSince($0) <= Self.reloadWindow } + [now]
  }

  /// `page` is gone (closed, or another site's document).
  public mutating func forget(page: UUID) {
    popupClosedAt[page] = nil
    reloadsAt[page] = nil
    firstRefusalAt[page] = nil
    siteOf[page] = nil
  }

  /// A refusal on `page`, whose site is `site`. Returns the trigger when the nudge shows now (it's then counted as shown).
  public mutating func refused(page: UUID, site: String, reason: StorageAccessRefusal, at now: Date) -> Trigger? {
    if let earlier = siteOf[page], earlier != site { forget(page: page) }
    siteOf[page] = site
    guard reason != .cookiesBlocked else { return nil }
    let firstRefusal = firstRefusalAt[page]
    if firstRefusal == nil { firstRefusalAt[page] = now }
    if let shown = shownAt[site], now.timeIntervalSince(shown) < Self.quietPeriod { return nil }
    let trigger: Trigger?
    if let closed = popupClosedAt[page], now.timeIntervalSince(closed) <= Self.popupWindow {
      trigger = .afterPopup
    } else if let firstRefusal,
              (reloadsAt[page] ?? []).filter({ $0 > firstRefusal && now.timeIntervalSince($0) <= Self.reloadWindow }).count >= 2 {
      trigger = .afterReloads
    } else {
      trigger = nil
    }
    if trigger != nil {
      shownAt[site] = now
      popupClosedAt[page] = nil
      reloadsAt[page] = nil
    }
    return trigger
  }

  /// The toast's words for `trigger` on `site`'s page (`host`: "fancode.com"). The site is in the text line alone, so
  /// the title stays on one line.
  public static func copy(_ trigger: Trigger, host: String) -> (title: String, text: String, action: String) {
    switch trigger {
    case .afterPopup: return ("Sign-in may need third-party cookies", "on \(host)", "Allow them on this site")
    case .afterReloads: return ("This page may need third-party cookies", "on \(host)", "Allow on this site")
    }
  }
}
