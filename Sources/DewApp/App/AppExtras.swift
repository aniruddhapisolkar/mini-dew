import AppKit
import DewCore

/// What the private repository adds to the app (`Private/`, docs/public-repo.md): Dew Agent's chat, its panels and
/// page overlays, outside agents, Tidy, translation, billing's settings. One object, found by name at run time; each
/// area's hooks are a protocol of their own (`AppExtras.notifications`, …) that the object takes on in `Private/`. The
/// public repository's build has none, and each place a hook is asked goes on as if the feature weren't there.
@MainActor
enum AppExtras {
  static let object: NSObject? = (NSClassFromString("DewAppPrivateExtras") as? NSObject.Type)?.init()

  /// Whether this build has the private repository's features (Dew Agent, AI, billing).
  static var isPresent: Bool { object != nil }

  static var notifications: (any NotificationExtras)? { object as? any NotificationExtras }
}

/// Which of Dew Agent's or an outside agent's notifications was clicked (`AgentNotifications`).
struct AgentNotificationTarget: Sendable {
  /// A running job's page's question held for the person (`dewHeldAsk`).
  var heldAsk: String?
  /// An outside agent's prompt's thread in the hub.
  var outsideThread: UUID?
  /// A Dew Agent question's chat.
  var dewAgentChat: UUID?
  /// A page whose question is answered in Dew Agent's chat.
  var tab: UUID?
}

@MainActor
protocol NotificationExtras: AnyObject {
  /// Opens what the clicked notification is about.
  func open(_ target: AgentNotificationTarget)
}
