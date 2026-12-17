import Foundation

/// The macOS notification center (UNUserNotificationCenter) has one delegate per process, and two kinds of notification
/// share it: Dew's own (Dew Agent's and agents' questions) and sites' (Chromium posts them there with patch 0038).
/// Dew's delegate is the center's; Chromium hands it its own delegate when its notification service starts, and takes it
/// back when the service stops. A response or presentation goes to whoever posted the notification, told by Chromium's
/// own mark on its notifications: the notification id in their user info (`notificationId`, Chromium's
/// `kNotificationId`, which patch 0038 also uses to leave Dew's notifications out of its own lists). Anything without it
/// is Dew's, whatever its request identifier.
///
/// Chromium's `NotificationCategoryManager` sets the center's whole category set (`setNotificationCategories:`) for its
/// own action buttons, replacing any other: Dew's own notifications must not rely on categories of their own.
public final class NotificationCenterSharing: @unchecked Sendable {
  public enum Owner: Equatable, Sendable { case dew, sites }

  /// The user-info key Chromium puts its notification id under (`mac_notifications::kNotificationId`).
  public static let chromiumNotificationIdKey = "notificationId"

  /// Chromium's when its user info carries Chromium's notification id; Dew's otherwise.
  public static func owner(ofUserInfo userInfo: [AnyHashable: Any]) -> Owner {
    userInfo[chromiumNotificationIdKey] is String ? .sites : .dew
  }

  private let lock = NSLock()
  // Weak: Chromium's service owns its delegate (and the delegate outlives the service only until it is released).
  private weak var registered: AnyObject?

  public init() {}

  /// Chromium's delegate, while its notification service runs.
  public var chromiumDelegate: AnyObject? {
    lock.lock(); defer { lock.unlock() }
    return registered
  }

  /// Chromium's notification service started: its delegate gets sites' responses from now on. A newer service's
  /// delegate replaces an older one's.
  public func add(_ delegate: AnyObject) {
    lock.lock(); defer { lock.unlock() }
    registered = delegate
  }

  /// Chromium's notification service stopped. Only that service's own delegate is dropped: when a new service started
  /// before the old one was released, the new one stays.
  public func remove(_ delegate: AnyObject) {
    lock.lock(); defer { lock.unlock() }
    if registered === delegate { registered = nil }
  }
}
