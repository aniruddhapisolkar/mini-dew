import Foundation

/// A click on a site's notification lets that site bring one page forward once, for a short while, as Chrome lets it:
/// the page comes forward with its window, and Dew with it, on the window's desktop. The site says which page: by asking
/// to bring one of its pages forward (`ActivationReason.pageFocus`, `TabRuntime.activationRequested`), a `window.focus()`
/// from the notification's click handler or the site's service worker's `client.focus()`; or by opening one, the
/// worker's `clients.openWindow()` or the tab Chromium opens on the site when the notification's page is gone (a page
/// Chrome made with nothing in Dew asking, `TabRuntime.unparented`). An extension's notification (its own origin) lets
/// the extension bring any page forward, as its `tabs.update` does. A click whose site brings nothing forward leaves Dew
/// where it is, and any other such request only switches to the page.
public final class SiteNotificationClicks: @unchecked Sendable {
  public static let shared = SiteNotificationClicks()
  /// How long after the click: as long as Chromium lets a service worker bring a page forward after its
  /// `notificationclick` (Blink's window interaction timeout, 10 s).
  public static let lifetime: TimeInterval = 10

  /// The user-info key Chromium puts the notification's site under (`mac_notifications::kNotificationOrigin`).
  public static let originKey = "notificationOrigin"
  /// Chromium's mark for a notification of a private profile (`kNotificationIncognito`).
  public static let incognitoKey = "notificationIncognito"
  /// The responses Chromium takes as a click (`GetNotificationOperationFromAction`): the banner itself and its two
  /// action buttons (`kNotificationButtonOne`, `kNotificationButtonTwo`), each a `notificationclick`. Not Close, the
  /// banner's dismissal or Chromium's Settings.
  public static let clickActions: Set<String> = ["com.apple.UNNotificationDefaultActionIdentifier", "buttonOne", "buttonTwo"]

  private let lock = NSLock()
  private let now: () -> TimeInterval
  private var click: (site: String, at: TimeInterval)?
  private var tally = (clicks: 0, claims: 0)

  /// How many clicks were recorded and how many a page used, so far (tests: a click that changed nothing was heard).
  public var counts: (clicks: Int, claims: Int) { lock.withLock { tally } }

  public init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

  /// The person clicked a site's notification (Chromium's user info): a newer click replaces an older one. Not for a
  /// private profile's: Chromium shows none, and a private page never takes the person to another desktop.
  public func clicked(userInfo: [AnyHashable: Any]) {
    guard (userInfo[Self.incognitoKey] as? Bool) != true,
          let site = (userInfo[Self.originKey] as? String).flatMap(URL.init(string:)).flatMap(Self.site) else { return }
    lock.withLock {
      click = (site, now())
      tally.clicks += 1
    }
  }

  /// A page at `url` asks to come forward: true once, for a page of the clicked site while the click counts, or any
  /// page after an extension's notification. A page of another site leaves the click for the site's own.
  public func claim(pageURL url: URL?) -> Bool {
    guard let site = url.flatMap(Self.site) else { return false }
    return take { $0 == site || $0.hasPrefix("chrome-extension://") }
  }

  /// Chrome opened a page in front by itself, nothing in Dew asking (a worker's `clients.openWindow()`, which may open
  /// another site; the tab of the site Chromium opens when the notification's page is gone; an extension's
  /// `tabs.create`): true once while the click counts, whatever the page's site.
  public func claimOpenedPage() -> Bool { take { _ in true } }

  private func take(_ matches: (String) -> Bool) -> Bool {
    lock.withLock {
      guard let click else { return false }
      if now() - click.at > Self.lifetime {
        self.click = nil
        return false
      }
      guard matches(click.site) else { return false }
      self.click = nil
      tally.claims += 1
      return true
    }
  }

  /// `url`'s origin (scheme, host and port, a scheme's default port left out), as Chromium's notification origin.
  static func site(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
    let port = url.port.flatMap { (scheme == "https" && $0 == 443) || (scheme == "http" && $0 == 80) ? nil : $0 }
    return port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
  }
}
