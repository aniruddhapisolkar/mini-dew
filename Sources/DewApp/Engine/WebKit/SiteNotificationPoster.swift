import AppKit
import DewCore
import UniformTypeIdentifiers
import UserNotifications

/// Posts sites' notifications from Dew's WebKit pages through `UNUserNotificationCenter`, as Dew: the same app record
/// as Dew Agent's question notifications and Chromium's banners, so no new macOS prompt. Marked with
/// `SiteNotificationKeys.userInfoKey`, which `AgentNotifications` hands back here on a click (Chromium's carry its own
/// `notificationId`, so the center's sharing leaves them to Dew). No categories: Chromium owns the center's set.
///
/// macOS undecided: asked once, as Dew Agent's first question does, except on dev and test launches without
/// `--system-notifications` (those never ask; they post only when macOS already allowed the dev id).
@MainActor
final class SiteNotificationPoster {
  static let shared = SiteNotificationPoster()

  var mayAskMacOS = false
  /// E2E: takes the notification instead of macOS (true: shown). The test Macs run without Notification Center.
  var testDeliver: (@MainActor (Content) -> Bool)?
  /// E2E: told of every identifier taken off the screen.
  var testRemoved: (@MainActor ([String]) -> Void)?

  struct Content {
    var identifier: String
    var title: String
    /// The site's host, shown under the title (Chromium's layout).
    var site: String
    var body: String
    var icon: URL?
    var silent: Bool
  }

  /// Posts it (replacing one of the same identifier); `completion(false)` when macOS won't show it, or when it's no
  /// longer `isCurrent` as it would go out (closed, or a newer one of its tag took its identifier while macOS was asked
  /// or its icon fetched).
  func post(_ content: Content, isCurrent: @escaping @MainActor () -> Bool = { true }, completion: @escaping @MainActor (Bool) -> Void) {
    Task { @MainActor in
      if let testDeliver = self.testDeliver {
        completion(isCurrent() && testDeliver(content))
        return
      }
      let center = UNUserNotificationCenter.current()
      AgentNotifications.shared.install()
      switch await center.notificationSettings().authorizationStatus {
      case .authorized, .provisional, .ephemeral: break
      case .notDetermined:
        guard mayAskMacOS, (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else {
          completion(false)
          return
        }
      default:
        completion(false)
        return
      }
      let note = UNMutableNotificationContent()
      note.title = content.title
      note.subtitle = content.site
      note.body = content.body
      note.sound = content.silent ? nil : .default
      note.threadIdentifier = content.site
      note.userInfo = [SiteNotificationKeys.userInfoKey: content.identifier]
      if let icon = content.icon, let attachment = await Self.attachment(from: icon) { note.attachments = [attachment] }
      guard isCurrent() else { completion(false); return }
      do {
        try await center.add(UNNotificationRequest(identifier: content.identifier, content: note, trigger: nil))
        completion(true)
      } catch {
        NSLog("Dew: site notification not posted: %@", error.localizedDescription)
        completion(false)
      }
    }
  }

  func remove(_ identifiers: [String]) {
    guard !identifiers.isEmpty else { return }
    testRemoved?(identifiers)
    let center = UNUserNotificationCenter.current()
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
    center.removePendingNotificationRequests(withIdentifiers: identifiers)
  }

  /// `AgentNotifications`: the person clicked one of ours.
  func clicked(_ identifier: String) { WebKitNotifications.shared.clicked(identifier) }

  /// The page's `icon`, fetched without cookies (2 s, 2 MB at most) and attached; nil when it can't be.
  private static func attachment(from url: URL) async -> UNNotificationAttachment? {
    guard ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") else { return nil }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 2
    configuration.timeoutIntervalForResource = 2
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    let session = URLSession(configuration: configuration)
    defer { session.finishTasksAndInvalidate() }
    guard let data = try? await session.data(from: url).0, data.count <= 2_000_000,
          let image = NSImage(data: data), let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("dew-site-icon-\(UUID().uuidString).png")
    guard (try? png.write(to: file)) != nil else { return nil }
    return try? UNNotificationAttachment(identifier: "icon", url: file, options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier])
  }
}
