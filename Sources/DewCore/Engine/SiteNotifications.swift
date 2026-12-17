import Foundation

/// A site's notifications on a page Dew shows itself (a WebKit page): what its permission question gets, what an answer
/// keeps and what the page may show. The site's settings are Chromium's content settings for the page's profile (its
/// prompts' answers and Website settings), so a site's pages agree whichever engine shows them.
public enum SiteNotificationPolicy {
  public enum Request: Equatable, Sendable { case allow, deny, ask }

  /// A page's `Notification.requestPermission()`. A private page never notifies (Chrome's incognito refuses without a
  /// prompt); a site already allowed or blocked is answered without one.
  public static func request(setting: ContentSettingValue, isPrivate: Bool) -> Request {
    if isPrivate { return .deny }
    switch setting {
    case .allow: return .allow
    case .block: return .deny
    case .ask, .default: return .ask
    }
  }

  /// What `Notification.permission` says: true "granted", false "denied", nil "default".
  public static func pageState(setting: ContentSettingValue, isPrivate: Bool) -> Bool? {
    if isPrivate { return nil }
    switch setting {
    case .allow: return true
    case .block: return false
    case .ask, .default: return nil
    }
  }

  public struct Answer: Equatable, Sendable {
    /// Written to the site's setting for the origin (nil: nothing is kept).
    public var keep: ContentSettingValue?
    /// What the page's request resolves to (WebKit's answer has only granted / denied).
    public var granted: Bool
    /// The page goes back to "default" right after: nothing was kept, so it may ask again (Chromium's page hears
    /// "default" for a Don't allow without Remember).
    public var forget: Bool
  }

  /// The person's answer on Dew's card. Allow is kept, as Chrome keeps a notification Allow (it has no one-time
  /// grant); Don't allow is kept only with Remember.
  public static func answer(_ decision: PermissionDecision, remember: Bool) -> Answer {
    switch decision {
    case .allow: return Answer(keep: .allow, granted: true, forget: false)
    case .deny where remember: return Answer(keep: .block, granted: false, forget: false)
    case .deny, .dismiss: return Answer(keep: nil, granted: false, forget: true)
    }
  }

  /// Whether a notification goes out now: its site allowed in its page's profile (checked again at the show), and not
  /// a private page. ("From webpages" muting is the page's, decided before this.)
  public static func mayShow(setting: ContentSettingValue, isPrivate: Bool) -> Bool {
    !isPrivate && setting == .allow
  }
}

/// The notifications of Dew's own pages that are on screen (in macOS's Notification Center), by the identifier macOS
/// knows them by. A site's notification with the same tag replaces its earlier one (the same identifier, so macOS
/// replaces the banner), per profile and origin. `Payload` is what the engine needs to answer the page.
@MainActor
public final class SiteNotificationRegistry<Payload: AnyObject> {
  public struct Key: Hashable, Sendable {
    public var profile: String
    public var origin: String
    public var tag: String
    public init(profile: String, origin: String, tag: String) { self.profile = profile; self.origin = origin; self.tag = tag }
  }

  private var entries: [String: (key: Key?, payload: Payload)] = [:]
  private var byKey: [Key: String] = [:]
  private var next = 0
  private let prefix = "dew.site."

  public init() {}

  /// Records a notification about to be posted. Returns its identifier and the one it replaces (same tag), if any.
  public func add(_ payload: Payload, key: Key?) -> (identifier: String, replaced: Payload?) {
    if let key, let id = byKey[key], let old = entries[id] {
      entries[id] = (key, payload)
      return (id, old.payload)
    }
    next += 1
    let id = prefix + String(next)
    entries[id] = (key, payload)
    if let key { byKey[key] = id }
    return (id, nil)
  }

  public func payload(for identifier: String) -> Payload? { entries[identifier]?.payload }

  /// Forgets a notification (clicked, closed by the page, its page gone). Returns what it held.
  @discardableResult public func remove(_ identifier: String) -> Payload? {
    guard let entry = entries.removeValue(forKey: identifier) else { return nil }
    if let key = entry.key, byKey[key] == identifier { byKey[key] = nil }
    return entry.payload
  }

  /// Forgets every notification `matching` holds for; returns their identifiers (to take off the screen).
  @discardableResult public func removeAll(where matching: (Payload) -> Bool) -> [String] {
    let ids = entries.filter { matching($0.value.payload) }.map(\.key).sorted()
    for id in ids { remove(id) }
    return ids
  }

  /// The identifier of a site notification in a delivered notification's user info; nil for Chromium's and Dew's own.
  public nonisolated static func identifier(in userInfo: [AnyHashable: Any]) -> String? {
    userInfo[SiteNotificationKeys.userInfoKey] as? String
  }
}

public enum SiteNotificationKeys {
  /// The user-info key marking a notification as a site's from a Dew page (its identifier as the value). Chromium's
  /// carry its own `notificationId`; Dew's own (Dew Agent's questions) carry neither.
  public static let userInfoKey = "dewSiteNotification"
}
