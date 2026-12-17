import AppKit
import DewCore

extension AppExtras {
  static var backendWiring: (any BackendWiringExtras)? { object as? any BackendWiringExtras }
}

/// The private side's part of a profile's backend (`AppDelegate.installBackend`): Dew Agent's features on it, billing's
/// pages and the landing page's plan links. Without it the backend signs in and syncs, nothing more.
@MainActor
protocol BackendWiringExtras: AnyObject {
  /// The backend was made: the private side's settings on the open account, sealed with a key `sealStore` keeps by name
  /// (`sealNames`: the names it keeps now, for a seal from before Dew Agent's rename: `DewAgentAutoModeSeal.moveEarlier`).
  func backendMade(_ backend: DewBackend, app: AppState, sealNames: @escaping () -> [String], sealStore: (String) -> any DewTokenStore)
  /// The backend's hooks are set: Dew Agent's features (rewording, Rename downloads, the chat, Tidy) and billing's pages.
  func backendWired(_ backend: DewBackend, app: AppState, env: CommandEnvironment)
  /// A page navigating to `url` is the private side's to handle (a checkout come back, a plan's link): handled (true).
  func intercepts(_ url: URL, tabID: UUID?, in app: AppState) -> Bool
  /// Whether `url` is one `intercepts` handles, before it loads.
  func isInterceptedURL(_ url: URL, backend: DewBackend) -> Bool
  /// Whether `url` may be one `intercepts` handles, before the backend is made (a link opened at launch): held for it.
  func isEarlyInterceptedURL(_ url: URL, apiBase: URL?) -> Bool
  /// The person just signed in: what asked for the account goes on.
  func signedIn(_ app: AppState)
}
