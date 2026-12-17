import Foundation

/// What the private repository adds to DewCore: Dew Agent, Dew's other AI features and billing (`Private/`,
/// docs/public-repo.md). Public code reaches it only through this protocol, found by name at run time
/// (`DewExtras.core`), so the public repository's build, which has no `Private/`, builds and runs without it: every
/// hook answers as if the feature weren't there.
public protocol DewCoreExtras: AnyObject, Sendable {
  init()
  /// A chat went away (deleted, or its thread): its kept files go too.
  @MainActor func removeChatFiles(_ id: UUID)
  /// A page's report as SessionStore saved it (`PageReport.persistenceJSON`), or nil when it can't come back.
  @MainActor func restorePageReport(_ json: String) -> (any PageReport)?
  /// A profile's backend was made (`DewBackend.init`), started (`start`), or signed out or stopped (`stop`).
  @MainActor func backendMade(_ backend: DewBackend)
  @MainActor func backendStarted(_ backend: DewBackend)
  @MainActor func backendSignedOut(_ backend: DewBackend)
  /// A Dew Agent step is running that holds the person's data: its pages may only go to the sites it was allowed
  /// (`agentAllowsNavigation`).
  @MainActor var agentWatchesNavigation: Bool { get }
  /// Whether `tab` (or a page it opened, `opener`) may go to `url` while a step watches.
  @MainActor func agentAllowsNavigation(_ tab: UUID, opener: UUID?, to url: URL) -> Bool
  /// A Dew Agent chat's finished turns as events, so another Mac draws the chat (`BrowserLibrary.settleAgentThreadSync`):
  /// from `transcript` when its thread's row keeps one, else from wherever the chat itself is kept. Asked at every sync
  /// round for each thread with no events yet, so an implementation that reads the chat reads it once.
  @MainActor func mirrorDewAgentTurns(_ library: BrowserLibrary, _ thread: UUID, transcript: String?)
  /// The logo of a known agent by its caller key (`KnownAgent.logoAsset`), if Dew has one.
  func agentLogoTile(forCallerKey key: String) -> String?
  /// The library was read at launch, before anything shows it: a Dew Agent run Dew didn't save on its way out (a crash, a
  /// force quit) comes back from its run journal as a quit would have saved it. Throws when the journal can't be read.
  @MainActor func libraryRead(_ library: BrowserLibrary, in database: AppDatabase) throws
  /// Whether billing is on for the backend's account (Plan & usage's rows show in Settings' search).
  @MainActor func billingIsOn(_ backend: DewBackend) -> Bool
  /// The usage events the private side sends, for the list of everything Dew sends (`AnalyticsEvent.catalog`).
  var analyticsCatalog: [AnalyticsEvent.CatalogEntry] { get }
}

public extension DewCoreExtras {
  @MainActor func removeChatFiles(_ id: UUID) {}
  func agentLogoTile(forCallerKey key: String) -> String? { nil }
  @MainActor func mirrorDewAgentTurns(_ library: BrowserLibrary, _ thread: UUID, transcript: String?) {}
  @MainActor var agentWatchesNavigation: Bool { false }
  @MainActor func agentAllowsNavigation(_ tab: UUID, opener: UUID?, to url: URL) -> Bool { true }
  @MainActor func backendMade(_ backend: DewBackend) {}
  @MainActor func backendStarted(_ backend: DewBackend) {}
  @MainActor func backendSignedOut(_ backend: DewBackend) {}
  @MainActor func restorePageReport(_ json: String) -> (any PageReport)? { nil }
  @MainActor func libraryRead(_ library: BrowserLibrary, in database: AppDatabase) throws {}
  @MainActor func billingIsOn(_ backend: DewBackend) -> Bool { false }
  var analyticsCatalog: [AnalyticsEvent.CatalogEntry] { [] }
}

public enum DewExtras {
  /// The private side of DewCore (`@objc(DewCorePrivateExtras)` in `Private/`), or nil in a public build.
  public static let core: (any DewCoreExtras)? = (NSClassFromString("DewCorePrivateExtras") as? any DewCoreExtras.Type)?.init()

  /// Whether this build has the private repository's features (Dew Agent, AI, billing).
  public static var hasPrivateFeatures: Bool { core != nil }
}
