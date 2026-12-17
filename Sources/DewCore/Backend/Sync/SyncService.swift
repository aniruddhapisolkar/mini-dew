import CoreGraphics
import CryptoKit
import Foundation
import Observation

/// Auto-sync's switches: Workspaces & Pages (with it, everything live sync carries) and Cookies; none = off (the
/// default). The grid turns Workspaces & Pages on whenever Cookies is. Incognito never syncs, which a grayed-out tile
/// says (`AutoSyncGrid`). Kept on each Mac (`Keys`), never synced: one Mac can stop syncing while the others go on.
public struct AutoSyncOptions: OptionSet, Sendable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let session = AutoSyncOptions(rawValue: 1 << 0)
  public static let cookies = AutoSyncOptions(rawValue: 1 << 1)
  /// The grid's selectable tiles, in order (a grayed-out "Incognito · Never synced" follows them).
  public static let tiles: [AutoSyncOptions] = [.session, .cookies]

  /// "Session", "Cookies".
  public var asStringsArray: [String] {
    var result: [String] = []
    if contains(.session) { result.append("Session") }
    if contains(.cookies) { result.append("Cookies") }
    return result
  }

  /// A tile's icon, title and text.
  public var tile: (icon: String, title: String, text: String) {
    switch self {
    case .session: return ("🗂", "Workspaces & Pages", "Same on every Mac")
    case .cookies: return ("🍪", "Cookies", "Stay logged in everywhere")
    default: return ("", "", "")
    }
  }

  /// Tapping `option`: it toggles; turning the session
  /// off turns everything off; turning anything on turns the session on.
  public func toggling(_ option: AutoSyncOptions) -> AutoSyncOptions {
    var value = self
    if value.contains(option) { value.remove(option) } else { value.insert(option) }
    if !value.contains(.session) {
      if contains(.session) { value = [] } else if !value.isEmpty { value.insert(.session) }
    }
    return value
  }
}

/// Sync's switches and account (`DewBackend.sync`): what auto-sync syncs, and which account it belongs to. The syncing
/// itself is live sync's (`LiveSyncService`), which follows this service.
///
/// - **Auto-sync belongs to an account.** Another account signing in finds auto-sync off (the session of one account
///   never flows into another's cloud by itself).
/// - **Per Mac.** The switches are this Mac's: turning sync off here leaves the other Macs syncing.
/// - **Errors are shown**: toasts for what the user started, `lastError` otherwise.
@MainActor
@Observable
public final class SyncService {
  public enum Status: Equatable, Sendable {
    case idle, syncing
    public var isSyncing: Bool { self != .idle }
  }

  public enum Keys {
    /// Auto-sync's two switches (`AutoSyncOptions`).
    public static let syncsWorkspaces = "syncWorkspaces"
    public static let syncsCookies = "syncCookies"
    /// The account auto-sync was turned on for (its `GET /users` id): data an account takes over keeps auto-sync only for
    /// it (`accountSeen`).
    public static let autoSyncAccount = "sync.autoSyncAccount"
    /// The last account seen (an account switch resets the status).
    public static let lastAccount = "sync.lastAccount"
    public static let lastSync = "sync.lastSync"
    /// This Mac seals the account's history end to end. Off for everyone until
    /// approval on another Mac lands.
    public static let encryptedHistory = "sync.encryptedHistory"
    /// A new Mac's Cookies switch follows the account's other Macs at its first join (`carryCookiesOnJoin`): the account
    /// it's due for, cleared once applied.
    public static let cookiesFromOtherMacs = "sync.cookiesFromOtherMacs"
    /// The person set Cookies on this Mac (Settings, the auto-sync dialog): no new-Mac carry overrides it.
    public static let cookiesChosen = "sync.cookiesChosen"
  }

  public var status: Status { live?.isSyncing == true ? .syncing : .idle }
  public private(set) var autoSync: AutoSyncOptions
  /// Last time a sync went through (live sync's push or pull).
  public private(set) var lastSync: Date?
  /// The last failure (nil after a success), for Settings › Account.
  public private(set) var lastError: String?

  public let account: DewAccount
  public let api: DewAPIClient
  public let config: DewBackendConfig
  /// For its hooks only (toasts, the sign-in modal); the backend owns this service.
  @ObservationIgnored public private(set) weak var backend: DewBackend?
  @ObservationIgnored let defaults: UserDefaults
  @ObservationIgnored public weak var modals: ModalCenter?
  /// Live sync, which follows the account and these switches.
  @ObservationIgnored public weak var live: LiveSyncService?
  /// Where this Mac keeps encrypted sync's key, live sync running or not (Delete account deletes iCloud Keychain's copy
  /// with it).
  @ObservationIgnored public var keyStore: (any SyncKeyStore)?
  /// Opens the recovery code page (the app's; Settings › Account › Sync's row).
  @ObservationIgnored public var openRecoveryCodePage: (@MainActor () -> Void)?
  @ObservationIgnored public var now: () -> Date = Date.init
  @ObservationIgnored private var started = false
  /// The account behind a token, from the account's last `GET /v1/me` (when its profile doesn't have it).
  @ObservationIgnored private var refreshedUser: (token: String, id: UUID)?
  /// Seconds since the last key press anywhere (a prompt the user didn't ask for waits until typing stops).
  @ObservationIgnored public var secondsSinceLastKey: () -> TimeInterval = {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
  }
  /// How long the join question waits for typing to stop, and how often it looks.
  nonisolated static let quietKeyboard: TimeInterval = 2
  @ObservationIgnored public var quietPoll: Duration = .seconds(1)
  /// The join question this service presented, and its wait for a quiet moment.
  @ObservationIgnored private var joinModal: Modal?
  @ObservationIgnored private var joinWait: Task<Void, Never>?

  public init(backend: DewBackend, defaults: UserDefaults, modals: ModalCenter?) {
    self.backend = backend
    account = backend.account
    api = backend.api
    config = backend.config
    self.defaults = defaults
    self.modals = modals
    autoSync = Self.storedAutoSync(in: defaults)
    lastSync = (defaults.object(forKey: Keys.lastSync) as? Double).map(Date.init(timeIntervalSince1970:))
  }

  /// Follows the account (call before `DewBackend.start()`): a check-in or sign-in turns live sync on, a sign-out off.
  public func start() {
    guard !started else { return }
    started = true
    let account = self.account
    let previousRefreshed = account.onUserRefreshed
    account.onUserRefreshed = { [weak self] user, afterSignIn in
      previousRefreshed?(user, afterSignIn)
      self?.userRefreshed(user, afterSignIn: afterSignIn)
    }
    let previousSignedOut = account.onSignedOut
    account.onSignedOut = { [weak self] in
      previousSignedOut?()
      self?.signedOut()
    }
  }

  /// Auto-sync as saved.
  public static func storedAutoSync(in defaults: UserDefaults) -> AutoSyncOptions {
    var options: AutoSyncOptions = []
    if defaults.bool(forKey: Keys.syncsWorkspaces) { options.insert(.session) }
    if defaults.bool(forKey: Keys.syncsCookies) { options.insert(.cookies) }
    return options
  }

  public static func store(_ options: AutoSyncOptions, in defaults: UserDefaults) {
    defaults.set(options.contains(.session), forKey: Keys.syncsWorkspaces)
    defaults.set(options.contains(.cookies), forKey: Keys.syncsCookies)
  }

  // MARK: Preferences

  /// Saves, optionally toasts "Auto-sync preferences updated!", and
  /// live sync follows at once. The switches are the open data's (each account has its own: `AccountData`); turned on,
  /// they're the signed-in account's (or the next one's to sign in). `chosen`: the person set them (Settings, the auto-sync
  /// dialog), not setup or a sign-in: a change to Cookies is theirs (`Keys.cookiesChosen`), and live sync stopping
  /// tells the account at once that this Mac no longer syncs cookies (`LiveSyncService.stopsByChoice`).
  public func setAutoSync(_ value: AutoSyncOptions, showNotification: Bool, chosen: Bool = false) {
    let cookiePreferenceChanged = autoSync.contains(.cookies) != value.contains(.cookies)
    if chosen, cookiePreferenceChanged {
      defaults.set(true, forKey: Keys.cookiesChosen)
      defaults.removeObject(forKey: Keys.cookiesFromOtherMacs)
    }
    if chosen { live?.stopsByChoice = true }
    defer { live?.stopsByChoice = false }
    autoSync = value
    Self.store(value, in: defaults)
    if value.isEmpty {
      defaults.removeObject(forKey: Keys.autoSyncAccount)
    } else {
      // Signed out: the next account to sign in here (`""`).
      defaults.set(currentAccountID?.uuidString ?? "", forKey: Keys.autoSyncAccount)
    }
    if showNotification {
      let subtitle = value.isEmpty ? "Off" : value.asStringsArray.joined(separator: ", ")
      backend?.toast?("Auto-sync preferences updated!", subtitle, "cloud.circle.fill", false)
    }
    live?.refresh()
    if cookiePreferenceChanged { live?.cookiePreferenceChanged() }
  }

  /// A new Mac for this account (setup pending, its library synced from the account): at its first join, its Cookies
  /// switch turns on if another of the account's Macs syncs cookies (`LiveSyncService.carryCookiesIfDue`), once. Not
  /// once the person set Cookies here.
  public func carryCookiesOnJoin(userID: String) {
    guard !defaults.bool(forKey: Keys.cookiesChosen) else { return }
    defaults.set(Self.accountUUID(userID).uuidString, forKey: Keys.cookiesFromOtherMacs)
  }

  /// Setup's Skip for now, while a new Mac waits for the key: sync goes off on this Mac, Workspaces & Pages and Cookies,
  /// and the account hears it no longer syncs cookies. Not the person's choice of Cookies: their carry from the other
  /// Macs is due again, for when sync is turned on here later (Settings, the auto-sync dialog).
  public func skipForNow() {
    live?.stopsByChoice = true
    defer { live?.stopsByChoice = false }
    setAutoSync([], showNotification: false)
    guard let id = currentAccountID, !defaults.bool(forKey: Keys.cookiesChosen) else { return }
    defaults.set(id.uuidString, forKey: Keys.cookiesFromOtherMacs)
  }

  // MARK: Account events

  func userRefreshed(_ user: DewUser, afterSignIn: Bool) {
    if let token = account.token { refreshedUser = (token, Self.accountUUID(user.id)) }
    accountSeen(user)
    live?.refresh()
  }

  /// A different account than the last one: the status is its own. Data an account takes over (the Mac's from before
  /// accounts, which the first account to sign in here claims; or any, in a launch without account data) keeps auto-sync
  /// on only if it was on for that account: a sign-in by someone else (a shared Mac, a link to another address) must
  /// never send this session to their cloud. An account's own folder keeps its switches.
  func accountSeen(_ user: DewUser) {
    let id = Self.accountUUID(user.id).uuidString
    let wasOwner = isAutoSyncOwner(id: id)
    let last = defaults.string(forKey: Keys.lastAccount)
    if last != id {
      defaults.set(id, forKey: Keys.lastAccount)
      if last != nil {
        lastSync = nil
        lastError = nil
        defaults.removeObject(forKey: Keys.lastSync)
      }
    }
    guard !autoSync.isEmpty else { return }
    // Without account data (automated runs, `--account-data=off`: test and dev launches), any account is checked, as
    // before accounts had their own data; `ownsOpenData` is then true for whoever is signed in.
    let ownFolder = account.accountData.map { $0.ownerAtLaunch == user.id } ?? false
    guard !ownFolder, !wasOwner else {
      defaults.set(id, forKey: Keys.autoSyncAccount)
      return
    }
    autoSync = []
    Self.store([], in: defaults)
    defaults.removeObject(forKey: Keys.autoSyncAccount)
    let email = user.email.isEmpty ? (account.profile?.email ?? "this account") : user.email
    backend?.toast?("Auto-sync is off for \(email)", "Turn it on in Settings › Account.", "icloud.slash", false)
  }

  /// Whether auto-sync was on for this account: who turned it on (`autoSyncAccount`; empty, turned on while signed out:
  /// the next account to sign in), else the account live sync last ran for on this data. Nothing saying whose: no one's.
  private func isAutoSyncOwner(id: String) -> Bool {
    if let owner = defaults.string(forKey: Keys.autoSyncAccount) { return owner == id || owner.isEmpty }
    return live?.savedAccountID() == id
  }

  func signedOut() {
    live?.refresh()
  }

  /// Another account's data opens in this process: its live sync stops for good (the next data's backend has its own).
  public func stop() {
    live?.stop()
    live = nil
  }

  // MARK: Commands

  /// "Sync now" (Settings › Account): live sync's push and pull at once. Signed out, the
  /// sign-in; with auto-sync off, a hint where to turn it on.
  public func syncNow() async {
    guard account.isSignedIn else { backend?.askToSignIn(for: .sync); return }
    guard account.ownsOpenData else { return }
    guard !autoSync.isEmpty, let live else {
      backend?.toast?("Sync is off", "Pick what to sync in Settings › Account.", "icloud.slash", false)
      return
    }
    // A join waits for its answer: the question again (once answered, the sync it started goes on).
    if live.awaitsJoinAnswer, let question = live.joinQuestion {
      presentJoinQuestion(question)
      return
    }
    // Waiting for the session of an account another Mac reset: asked now, whatever it has.
    live.askWhileWaiting()
    await live.syncNow()
  }

  // MARK: Joining with a session of this Mac's own

  public static let joinTitle = "Combine this Mac with your account?"

  /// "This Mac: 4 workspaces, 37 pages" and "Your account: 6 workspaces, 52 pages" on lines of their own ("Your account:
  /// empty" for an account another Mac reset that has nothing yet), then what each answer does, kept short.
  public static func joinMessage(_ question: LiveJoinQuestion) -> String {
    func count(_ c: LiveJoinQuestion.Count) -> String {
      if c == .init() { return "empty" }
      return "\(c.workspaces) \(c.workspaces == 1 ? "workspace" : "workspaces"), \(c.pages) \(c.pages == 1 ? "page" : "pages")"
    }
    return "This Mac: \(count(question.mac))\nYour account: \(count(question.account))\n\n"
      + "Combine: keep both.\n"
      + "Use your account's session: this Mac's workspaces and pages are replaced with the ones saved in your account."
  }

  /// Live sync's join question (`LiveSyncService.asksJoin`): shown when no other modal is up and typing has stopped
  /// (a prompt the user didn't ask for never takes a keystroke); nil takes it away. Esc closes it unanswered: nothing
  /// goes up, and it's asked again at the next launch, account switch or "Sync now". A new question (the account was
  /// reset meanwhile) takes the place of one on screen at once: its buttons answer only the question they show.
  public func showJoinQuestion(_ question: LiveJoinQuestion?) {
    joinWait?.cancel()
    joinWait = nil
    let joinIsUp = joinModal.map { modals?.modal == $0 } ?? false
    guard let question else {
      if joinIsUp { modals?.dismiss() }
      joinModal = nil
      return
    }
    if joinIsUp || isQuietMoment() { presentJoinQuestion(question); return }
    let poll = quietPoll
    // Until it's answered: the counts may change meanwhile (a sync while typing), and the question shown is the
    // current one.
    joinWait = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: poll) } catch { return }
        guard let self, let live = self.live, live.awaitsJoinAnswer, let current = live.joinQuestion else { return }
        if self.isQuietMoment() {
          self.joinWait = nil
          self.presentJoinQuestion(current)
          return
        }
      }
    }
  }

  private func presentJoinQuestion(_ question: LiveJoinQuestion) {
    joinWait?.cancel()
    joinWait = nil
    let answer = { [weak self] (choice: LiveJoinChoice) in
      guard let self else { return }
      if let joinModal = self.joinModal, self.modals?.modal == joinModal { self.modals?.dismiss() }
      self.joinModal = nil
      self.live?.answerJoin(choice, to: question)
    }
    let modal = Modal.sensitiveOperation(SensitiveOperation(
      title: Self.joinTitle, message: Self.joinMessage(question), icon: .symbol("arrow.triangle.merge"),
      // The second answer looks like Cancel (the secondary fill reads as disabled), without its Esc; so the dialog's own
      // Cancel is given here (it adds one only when no button has that look). ⏎ is Combine, Esc is Cancel.
      buttons: [
        ModalButton(title: "Combine", style: .mainAction) { answer(.combine) },
        ModalButton(title: "Use your account's session", style: .cancelAction, shortcutEnabled: false) { answer(.useAccount) },
        ModalButton(title: "Cancel", style: .cancelAction) { [weak self] in self?.modals?.dismiss() },
      ], large: true))
    joinModal = modal
    modals?.present(modal)
  }

  /// No modal (a sign-in, too, is left to finish) and no key pressed for `quietKeyboard` seconds.
  func isQuietMoment() -> Bool {
    modals?.modal == nil && secondsSinceLastKey() >= Self.quietKeyboard
  }

  // MARK: Live sync's results

  /// A push or pull went through.
  func noteSynced() {
    let date = now()
    lastSync = date
    lastError = nil
    defaults.set(date.timeIntervalSince1970, forKey: Keys.lastSync)
  }

  func noteFailure(_ message: String?) {
    lastError = message
  }

  /// The signed-in account's id: its profile's, else the one the account's last `GET /v1/me` returned for this token.
  public var currentAccountID: UUID? {
    guard let token = account.token else { return nil }
    if let id = account.profile?.userID { return Self.accountUUID(id) }
    return refreshedUser?.token == token ? refreshedUser?.id : nil
  }

  /// Dew account ids are strings; live sync's state uses a UUID made from one (stable, name-based).
  public static func accountUUID(_ id: String) -> UUID {
    if let uuid = UUID(uuidString: id) { return uuid }
    var b = Array(SHA256.hash(data: Data("dew-account:\(id)".utf8)).prefix(16))
    b[6] = (b[6] & 0x0f) | 0x50
    b[8] = (b[8] & 0x3f) | 0x80
    return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
  }

  // MARK: UI helpers

  /// "Mon 29 Sep, 11:26 AM".
  public static func format(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "E dd MMM, hh:mm a"
    return formatter.string(from: date)
  }

  /// "a few seconds ago" under a minute, else the short relative form ("3 min.
  /// ago").
  public static func relative(_ date: Date, now: Date = Date()) -> String {
    if abs(date.timeIntervalSince(now)) < 60 { return "a few seconds ago" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .short
    return formatter.localizedString(for: date, relativeTo: now.addingTimeInterval(1))
  }

  /// Seconds from `now` until `relative(date)` says something else: at a minute, then at each whole unit it shows (a
  /// minute, an hour, a day, a week), counted a second on as it counts them. At least a second.
  public static func relativeChange(_ date: Date, now: Date = Date()) -> TimeInterval {
    let elapsed = now.timeIntervalSince(date)
    if elapsed < 60 { return max(1, 60 - elapsed) }
    let counted = elapsed + 1
    let unit: TimeInterval = counted < 3_600 ? 60 : counted < 86_400 ? 3_600 : counted < 604_800 ? 86_400 : 604_800
    return max(1, ((counted / unit).rounded(.down) + 1) * unit - counted)
  }

  static func message(_ error: any Error) -> String {
    if let error = error as? DewAPIError { return error.errorDescription ?? "\(error)" }
    if let error = error as? LocalizedError, let text = error.errorDescription { return text }
    return error.localizedDescription
  }
}
