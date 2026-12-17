import AppKit
import DewCore
import UserNotifications

/// Clicking a question's notification shows its page (the person's click: Dew comes forward). The notification center's
/// delegate, shared with Chromium's for sites' notifications on an engine with patch 0038 (`NotificationCenterSharing`):
/// it becomes the center's delegate before Chromium starts (`DewEngineBootstrap.notificationCenterDelegate`), Chromium
/// hands it its own, and responses and presentations for sites' notifications go on to that one.
final class AgentNotifications: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
  static let shared = AgentNotifications()
  private var installed = false
  let sharing = NotificationCenterSharing()
  /// Tests: the request identifier of the last response Dew handled itself.
  @MainActor private(set) var lastOwnResponseForTesting: String?

  @MainActor func install() {
    guard !installed else { return }
    installed = true
    // On an engine with patch 0038 the engine made this the delegate before Chromium started; again is the same.
    if UNUserNotificationCenter.current().delegate !== self { UNUserNotificationCenter.current().delegate = self }
  }

  /// Chromium's notification service started (patch 0038): its delegate gets sites' responses.
  @objc(dew_addChromiumNotificationDelegate:) func addChromiumNotificationDelegate(_ delegate: AnyObject) {
    sharing.add(delegate)
  }

  /// Chromium's notification service stopped.
  @objc(dew_removeChromiumNotificationDelegate:) func removeChromiumNotificationDelegate(_ delegate: AnyObject) {
    sharing.remove(delegate)
  }

  /// A Dew Agent question's notification: the thread whose chat asks (`AgentThread.id`).
  static let dewAgentChatKey = "dewAgentChat"
  /// An outside agent's prompt's: its thread in the hub.
  static let outsideThreadKey = "outsideThread"
  /// A running job's page's question held for the person (`NeedsYou`).
  nonisolated static let heldAskKey = "dewHeldAsk"

  private var chromium: UNUserNotificationCenterDelegate? { sharing.chromiumDelegate as? UNUserNotificationCenterDelegate }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                              withCompletionHandler completionHandler: @escaping () -> Void) {
    // A site's notification from a WebKit page (`SiteNotificationPoster`; no Chromium id, so not Chromium's): its page
    // shows and hears the click.
    if let id = SiteNotificationRegistry<WebKitSiteNotification>.identifier(in: response.notification.request.content.userInfo) {
      completionHandler()
      if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
        Task { @MainActor in SiteNotificationPoster.shared.clicked(id) }
      }
      return
    }
    let isSites = NotificationCenterSharing.owner(ofUserInfo: response.notification.request.content.userInfo) == .sites
    // A click on a site's banner (or one of its action buttons, `SiteNotificationClicks.clickActions`) does what the
    // site chooses, as in Chrome, whose UN service asks macOS not to bring it forward (`shouldBackgroundDefaultAction`)
    // and only hands the click to the page or its service worker: the page it then brings forward or opens comes forward
    // with its window, and Dew with it, on that window's desktop
    // (`SiteNotificationClicks`, recorded before Chromium hears the click). A click that brings nothing forward leaves
    // Dew where it is. A banner left from an earlier run, before Chromium's delegate is back, has no one to hear it:
    // Dew comes forward, as before.
    if isSites, SiteNotificationClicks.clickActions.contains(response.actionIdentifier) {
      SiteNotificationClicks.shared.clicked(userInfo: response.notification.request.content.userInfo)
      if chromium == nil { Task { @MainActor in AppActivation.activate(ignoringOtherApps: true) } }
    }
    if isSites, let chromium,
       chromium.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
      chromium.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
      return
    }
    let identifier = response.notification.request.identifier
    let userInfo = response.notification.request.content.userInfo
    let outside = (userInfo[Self.outsideThreadKey] as? String).flatMap(UUID.init(uuidString:))
    let thread = (userInfo[Self.dewAgentChatKey] as? String).flatMap(UUID.init(uuidString:))
    let tab = (userInfo["tab"] as? String).flatMap(UUID.init(uuidString:))
    let heldAsk = userInfo[Self.heldAskKey] as? String
    let target = AgentNotificationTarget(heldAsk: heldAsk, outsideThread: outside, dewAgentChat: thread, tab: tab)
    // macOS only needs to know the response was taken; Dew acts on it on the main actor.
    completionHandler()
    Task { @MainActor in
      lastOwnResponseForTesting = identifier
      AppExtras.notifications?.open(target)
    }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if NotificationCenterSharing.owner(ofUserInfo: notification.request.content.userInfo) == .sites,
       let chromium,
       chromium.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
      chromium.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
      return
    }
    completionHandler([.banner, .sound])
  }
}
