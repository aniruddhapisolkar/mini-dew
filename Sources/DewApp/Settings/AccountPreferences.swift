import AppKit
import DewCore
import UniformTypeIdentifiers

/// Settings › Account (`AccountPreferencesView`, in AppKit): signed in, who you are with "Log out" on the same row, the
/// check-in's last error with "Retry"; signed out, "Sign in to Dew".
/// Then Sync (`SyncSettingsGroups`): the auto-sync tiles and, signed in, when this Mac last synced with "Sync now" and
/// "Restore a previous version" (`VersionHistorySettings`); last,
/// signed in, "Delete account" (`DELETE /v1/me`, after a confirmation).
@MainActor
enum AccountPreferences {
  /// The hand-made views a build hands back, kept while what they show is the same: the page builds again on an accent
  /// change and every 30 s, and a new profile row or grid would replace a Log out button or a tile under a press.
  @MainActor
  private final class Kept {
    var profileRow: (profile: DewAccount.Profile, view: AccountProfileRow)?
    var grid: (selection: AutoSyncOptions, narrow: Bool, view: AutoSyncGrid)?
  }

  /// Sync's tiles beside the card: three across the narrower column (671 − 256 − 24 = 391 pt; 363 inside the row).
  static let narrowTileWidth: CGFloat = 110

  /// The profile with a user id the card is for: before the check-in brings one (an old cached profile), none, so never a
  /// stand-in mascot.
  static func cardProfile(_ account: DewAccount) -> (profile: DewAccount.Profile, userID: String)? {
    guard account.isSignedIn, let profile = account.profile, let id = profile.userID, !id.isEmpty else { return nil }
    return (profile, id)
  }

  static func page(env: CommandEnvironment, app: AppState) -> NSView {
    let kept = Kept()
    let page = SettingsPage(app: app, id: "account") {
      guard let backend = env.backend else {
        return [Settings.Group(title: nil, footer: nil, rows: [Settings.Row(title: "Your account isn't available in this build.")])]
      }
      let account = backend.account
      var groups: [Settings.Group] = []
      if account.isSignedIn, let profile = account.profile {
        groups += signedIn(profile, account: account, backend: backend, env: env, app: app, kept: kept)
        if let sync = backend.sync { groups.append(syncGroup(sync, signedIn: true, narrow: cardProfile(account) != nil, env: env, app: app, kept: kept)) }
        groups.append(deleteAccountGroup(profile, account: account, env: env, app: app))
      } else {
        groups.append(Settings.Group(title: nil, footer: account.signedOutReason, rows: [
          Settings.Row(title: "Sign in to Dew",
                           subtitle: "Sync your workspaces and pages across your Macs, and use Dew Agent. Your pages on this Mac stay as they are.",
                           control: .button(title: "Sign in", prominent: true, id: "account.signIn") {
                             // Over Settings, which stays on Account; outside Settings, the card is the modal.
                             signIn(for: nil, env: env)
                           },
                           controlFrameID: "account.signIn"),
        ]))
        if let sync = backend.sync { groups.append(syncGroup(sync, signedIn: account.isSignedIn, narrow: false, env: env, app: app, kept: kept)) }
      }
      return groups
    }
    // "Last synced 3 min. ago" moves on as its time does while shown; Dew coming to the front reads it again too.
    Refresher.start(page) { env.backend?.sync?.lastSync.map { SyncService.relativeChange($0) } }
    page.reloadsOnActivation()
    guard let backend = env.backend else { return page }
    // Signed in, their member card stands on the left and the groups scroll beside it. One page either
    // way, so its scroll position survives the card arriving.
    return AccountCardPage(app: app, env: env, account: backend.account, page: page)
  }

  // MARK: Signed in

  private static func signedIn(_ profile: DewAccount.Profile, account: DewAccount, backend: DewBackend, env: CommandEnvironment,
                               app: AppState, kept: Kept) -> [Settings.Group] {
    let profileRow: AccountProfileRow
    if let row = kept.profileRow, row.profile == profile {
      profileRow = row.view
    } else {
      profileRow = AccountProfileRow(app: app, profile: profile, changeName: { changeName(account, env: env, app: app) }) {
        confirmLogOut(account, env: env)
      }
      kept.profileRow = (profile, profileRow)
    }
    var groups = [Settings.Group(title: nil, footer: nil, rows: [
      Settings.Row(title: profile.name, custom: { _ in (profileRow, 60) }),
    ])]
    // Only after an error, so an hourly check-in doesn't resize the tab; a retry shows its progress in the same row.
    if account.lastError != nil {
      let title = account.isCheckingIn ? "Checking your account…" : "Couldn't check your account"
      let row = account.isCheckingIn
        ? Settings.Row(title: title, subtitle: nil, control: .spinner)
        : Settings.Row(title: title, subtitle: account.lastError,
                           control: .button(title: "Retry", prominent: false, id: "account.retry") { Task { await account.checkIn() } })
      groups.append(Settings.Group(title: nil, footer: nil, rows: [row]))
    }
    return groups
  }

  /// The profile row's Change Name: "How should we call you?" over Settings, the account's name in its field
  /// (`CommandDialogs.nameCard`); Save renames the account (`PATCH /v1/me {name}`) and the row shows the new name.
  static func changeName(_ account: DewAccount, env: CommandEnvironment, app: AppState) {
    guard let sheets = PreferencesView.sheets(for: env), account.isSignedIn else { return }
    // A save that ends after this sheet gave way to another closes only its own.
    var token: UUID?
    let close: @MainActor () -> Void = { [weak sheets] in
      guard let sheets, let token, sheets.shownSheet?.token == token else { return }
      sheets.closeSheet()
    }
    var saving = false
    let card = CommandDialogs.nameCard(app: app, name: account.profile?.name ?? "", text: "It shows on your member card.",
                                       save: "Save", cancel: "Cancel", modals: env.modals,
                                       update: { try await account.updateName($0) }, close: close, saving: { saving = $0 })
    let sheet = SettingsSheet(id: "changeName", kind: .card(card, holdsOpen: { saving }))
    token = sheet.token
    sheets.present(sheet: sheet)
  }

  private static func confirmLogOut(_ account: DewAccount, env: CommandEnvironment) {
    let modals = env.modals
    // Over Settings: Settings stays, on Account, signed out or not (it closed, and Cancel opened it again).
    if let sheets = PreferencesView.sheets(for: env) {
      sheets.ask("logOut", AlertCatalog.logOut(activeDownloads: env.context.activeDownloadCount, logOut: { account.logOut() }, cancel: {}))
      return
    }
    modals.present(.sensitiveOperation(AlertCatalog.logOut(activeDownloads: env.context.activeDownloadCount, logOut: {
      account.logOut()
      modals.dismiss()
    }, cancel: { modals.present(.accountPreferences(.account)) })))
  }

  // MARK: Reset and delete account

  /// Last on the page, under Sync: Reset account (its dialog, `AppState.resetAccountOperation`: the synced data goes, a
  /// sealed account keeps its key unless asked), then Delete
  /// account, which deletes the account from Dew's servers after a confirmation (`DELETE /v1/me`; a spinner while it does).
  private static func deleteAccountGroup(_ profile: DewAccount.Profile, account: DewAccount, env: CommandEnvironment,
                                         app: AppState) -> Settings.Group {
    let reset = Settings.Row(title: "Reset account",
                             subtitle: "Clears synced data. Your Macs keep theirs.",
                             // One verb (design rule W5): the row says what's reset, and the gray line keeps its room.
                             control: .button(title: "Reset", prominent: false, id: "account.reset") {
                               confirmReset(env: env, app: app)
                             }, controlFrameID: "account.reset")
    let subtitle = "Your data on this Mac stays."
    let row = account.isDeletingAccount
      ? Settings.Row(title: "Delete account", subtitle: subtitle, control: .spinner)
      : Settings.Row(title: "Delete account", subtitle: subtitle,
                         control: .button(title: "Delete", prominent: false, id: "account.delete") {
                           confirmDelete(profile, account: account, env: env)
                         }, controlFrameID: "account.delete")
    return Settings.Group(title: nil, footer: nil, rows: [reset, row])
  }

  /// Turn on's dialog over Settings, as Reset account's, once the server has said which of the account's Macs run an
  /// older Dew. Only the person's click opens it.
  private static func confirmEncryption(_ live: LiveSyncService, env: CommandEnvironment, app: AppState) {
    if AgentInput.refuse(EncryptionOffer.agentRefusal) { return }
    guard PreferencesView.sheets(for: env) != nil else {
      app.askTurnOnEncryption(from: "settings")
      return
    }
    Task { @MainActor in
      await live.refreshEncryption()
      PreferencesView.sheets(for: env)?.ask("turnOnEncryption", app.encryptionOperation(from: "settings"))
    }
  }

  /// Over Settings, as Log out: Settings stays on Account. Its switch shows the dialog again in place.
  private static func confirmReset(env: CommandEnvironment, app: AppState) {
    guard let sheets = PreferencesView.sheets(for: env) else {
      app.askResetAccount()
      return
    }
    func ask(_ operation: SensitiveOperation) { sheets.ask("resetAccount", operation) }
    ask(app.resetAccountOperation(newKey: false, show: ask))
  }

  private static func confirmDelete(_ profile: DewAccount.Profile, account: DewAccount, env: CommandEnvironment) {
    let modals = env.modals
    let downloads = env.context.activeDownloadCount
    // Over Settings, as Log out: Settings stays on Account, signed out once it's done. Its switch shows it again in place.
    if let sheets = PreferencesView.sheets(for: env) {
      func ask(_ removeHere: Bool) {
        sheets.ask("deleteAccount", AlertCatalog.deleteAccount(email: profile.email, activeDownloads: downloads, removeHere: removeHere,
                                                                 delete: { deleteAccount(account, env: env, removeHere: $0) },
                                                                 changed: { ask($0) }, cancel: {}))
      }
      ask(false)
      return
    }
    func present(_ removeHere: Bool) {
      modals.present(.sensitiveOperation(AlertCatalog.deleteAccount(email: profile.email, activeDownloads: downloads, removeHere: removeHere, delete: {
        modals.present(.accountPreferences(.account))
        deleteAccount(account, env: env, removeHere: $0)
      }, changed: { present($0) }, cancel: { modals.present(.accountPreferences(.account)) })))
    }
    present(false)
  }

  /// `removeHere`: the account's data on this Mac goes too (Remove from this Mac), once the sign-out's switch has opened
  /// other data in its place (`Registry.foldersToRemove`, finished by the next launch if not then).
  private static func deleteAccount(_ account: DewAccount, env: CommandEnvironment, removeHere: Bool) {
    let context = env.context
    // The account's sync key opens nothing once it's gone: iCloud Keychain's copy goes too, on every device.
    let sync = env.backend?.sync
    let syncAccount = sync?.currentAccountID
    Task { @MainActor in
      do {
        try await account.deleteAccount(removeHere: removeHere)
        // From the key store itself: with live sync off too.
        if let syncAccount { sync?.keyStore?.deleteSynced(account: syncAccount.uuidString) }
        context.showToast(ToastRequest(title: "Your Dew account was deleted",
                                       subtitle: removeHere ? "Removing its data from this Mac." : "Your workspaces and pages stay on this Mac.",
                                       icon: "person.crop.circle.badge.xmark", sentiment: .positive))
      } catch {
        context.showToast(ToastRequest(title: "Couldn't delete your account", subtitle: DewAccount.message(error),
                                       icon: "exclamationmark.triangle.fill", sentiment: .negative))
      }
    }
  }

  /// The sign-in over Settings (outside Settings, the modal), saying what asked for it (`DewBackend.askToSignIn(for:)`).
  static func signIn(for ask: SignInAsk?, env: CommandEnvironment) {
    guard let sheets = PreferencesView.sheets(for: env) else { return env.backend?.askToSignIn(for: ask) ?? env.modals.present(.signIn) }
    env.backend?.signInAsk = ask
    sheets.signIn()
  }

  // MARK: Sync

  private static func syncGroup(_ sync: SyncService, signedIn: Bool, narrow: Bool, env: CommandEnvironment, app: AppState,
                                kept: Kept) -> Settings.Group {
    // Made when the choice changes (after the click that changed it), not on each build or call of the size closure.
    let selection = sync.autoSync
    let grid: AutoSyncGrid
    if let kept = kept.grid, kept.selection == selection, kept.narrow == narrow {
      grid = kept.view
    } else {
      grid = AutoSyncGrid(app: app, selection: selection, idPrefix: "preferences.sync.tile",
                              minimumTileWidth: narrow ? narrowTileWidth : AutoSyncGrid.defaultMinimumTileWidth) {
        let added = !$0.subtracting(sync.autoSync).isEmpty
        sync.setAutoSync($0, showNotification: false, chosen: true)
        // Something turned on signed out: the sign-in, saying Sync needs the account; the choice stays.
        if added, app.enforcesAccountGate, env.backend?.account.isSignedIn != true { signIn(for: .sync, env: env) }
      }
      kept.grid = (selection, narrow, grid)
    }
    var rows = [Settings.Row(title: "Sync", custom: { width in (grid, grid.height(width: width)) })]
    if signedIn {
      let title: String
      // Said once: with nothing chosen, the row says Sync is off (no footer repeating it).
      if sync.autoSync.isEmpty {
        title = "Sync is off"
      } else if sync.status.isSyncing {
        title = "Syncing…"
      } else if let last = sync.lastSync {
        title = "Last synced \(SyncService.relative(last, now: Date()))"
      } else {
        title = "Not synced yet"
      }
      // The account syncs with a newer Dew (`LiveSyncService.updateRequired`): Update Dew in Sync now's place. Waiting
      // for the account's key (encrypted, this Mac not let in yet, and asked: not during its first download, whose end
      // may bring iCloud Keychain's copy): what it waits for, with Open (the page that lets it in) in Sync now's place.
      let updateRequired = sync.live?.updateRequired == true
      let waitsForKey = !updateRequired && sync.live?.isActive == true && sync.live?.waitsForKey == true
      let control: Settings.Control = updateRequired
        ? .button(title: "Update Dew", prominent: true, id: "sync.updateDew") { [weak app] in app?.checkForUpdates() }
        : waitsForKey
          ? .button(title: "Open", prominent: false, id: "sync.openJoin") { sync.openRecoveryCodePage?() }
          : .button(title: "Sync now", prominent: false, id: "sync.syncNow") { Task { await sync.syncNow() } }
      var row = Settings.Row(title: updateRequired ? "Sync paused" : waitsForKey ? KeyAskText.waitingStatus : title, subtitle: sync.lastError,
                             control: control)
      row.controlDisabled = !updateRequired && !waitsForKey && (sync.status.isSyncing || sync.autoSync.isEmpty)
      rows.append(row.tagged(app: app, accessibility: "preferences.sync.status", controlFrame: "preferences.sync.syncNow"))
      // Version history (`VersionHistoryRow`): the list over Settings.
      rows.append(VersionHistorySettings.row(sync: sync, env: env, app: app))
      // End-to-end encryption (`EncryptionOffer`): Turn on while it's offered, then "Encrypting…" and On.
      if let live = sync.live, let state = EncryptionOffer.row(live) {
        let row: Settings.Row
        switch state {
        case .off:
          row = Settings.Row(title: EncryptionOffer.title, subtitle: EncryptionOffer.offLine,
                             control: .button(title: EncryptionOffer.turnOn, prominent: false, id: "sync.encryption") {
                               confirmEncryption(live, env: env, app: app)
                             })
        case .encrypting:
          row = Settings.Row(title: EncryptionOffer.title, subtitle: EncryptionOffer.encrypting, control: .spinner)
        case .on:
          row = Settings.Row(title: EncryptionOffer.title, subtitle: EncryptionOffer.onLine)
        }
        rows.append(row.tagged(app: app, accessibility: "preferences.sync.encryption", controlFrame: "preferences.sync.encryption"))
      }
      // The recovery code (`SyncPreferencesView.recoveryRow`), once the account's history is sealed.
      if let live = sync.live, live.accountKeyID != nil {
        let (subtitle, button) = RecoveryCodeRow.texts(live)
        let row = Settings.Row(title: RecoveryCodeRow.title, subtitle: subtitle,
                                   control: .button(title: button, prominent: false, id: "sync.recoveryCode") { sync.openRecoveryCodePage?() })
        rows.append(row.tagged(app: app, accessibility: "preferences.sync.recoveryCode", controlFrame: "preferences.sync.recoveryCode"))
      }
    }
    return Settings.Group(title: "Sync", footer: nil, rows: rows)
  }
}

/// The profile row: the picture or letter avatar (40 pt), the name (15 pt semibold) over the email (copied by a click,
/// a clipboard after it while hovered) and "· Signed in with …", and "Log out" at the end. A right-click on it (Log out
/// aside) opens its menu, Change Name; VoiceOver has it as an action on the name.
@MainActor
final class AccountProfileRow: NSView {
  private let app: AppState
  private let profile: DewAccount.Profile
  private let avatar = StillLayer()
  private let name = Label(labelWithString: "")
  private let email: CopyField
  private let method = Label(labelWithString: "")
  private let logOut = StandardButton()
  private let logOutLabel = Label(labelWithString: "Log out")
  private let changeName: () -> Void

  init(app: AppState, profile: DewAccount.Profile, changeName: @escaping () -> Void, logOut action: @escaping () -> Void) {
    self.app = app
    self.profile = profile
    self.changeName = changeName
    email = CopyField(text: profile.email, app: app)
    super.init(frame: .zero)
    wantsLayer = true
    avatar.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    avatar.cornerRadius = 20
    avatar.masksToBounds = true
    avatar.contentsGravity = .resizeAspectFill
    layer?.addSublayer(avatar)
    DewType.track(name, 15, weight: .semibold)
    name.stringValue = profile.name.trimmingCharacters(in: .whitespaces).isEmpty ? profile.email : profile.name
    // One line beside the card: a long email loses its middle, not its end.
    name.lineBreakMode = .byTruncatingMiddle
    ViewAnchors.tag(name, "account.name")
    name.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: Self.changeNameTitle) { changeName(); return true }])
    addSubview(name)
    ViewAnchors.tag(email, "account.email")
    addSubview(email)
    method.font = Settings.subtitleFont
    method.stringValue = profile.signInMethod.map { " · Signed in with \($0.displayName)" } ?? ""
    addSubview(method)
    logOutLabel.font = Settings.titleFont
    logOut.content.addSubview(logOutLabel)
    logOut.action = action
    logOut.setAccessibilityLabel("Log out")
    logOut.setAccessibilityIdentifier("preferences.button.account.logOut")
    ViewAnchors.tag(logOut, "preferences.button.account.logOut")
    ViewAnchors.tag(logOut, "account.logOut")
    addSubview(logOut)
    if let url = profile.profileURL {
      AvatarImages.load(url) { [weak self] _ in self?.needsLayout = true }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  static let changeNameTitle = "Change Name"

  /// The row's menu: Change Name. Log out keeps its own (none).
  static func menuItems(changeName: @escaping () -> Void) -> [DewMenuItem] {
    [.button(changeNameTitle) { changeName() }]
  }

  // Pointer action: account-menu
  override func menu(for event: NSEvent) -> NSMenu? {
    guard !logOut.frame.contains(convert(event.locationInWindow, from: nil)) else { return nil }
    return Menus.menu(Self.menuItems(changeName: changeName))
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let scale = window?.backingScaleFactor ?? 2
    let size: CGFloat = 40
    avatar.frame = CGRect(x: 14, y: (bounds.height - size) / 2, width: size, height: size)
    if let url = profile.profileURL, let image = AvatarImages.cached(url) {
      // The picture fills the circle (a first layout before it came drew the letter, unclipped).
      avatar.contents = image
      avatar.contentsScale = scale
      avatar.contentsGravity = .resizeAspectFill
      avatar.masksToBounds = true
    } else if let letter = SymbolImages.image(profile.initialSymbol, pointSize: size, weight: .regular,
                                             color: Self.tint(for: profile.email), appearance: appearance, scale: scale) {
      // The letter keeps its own size, centered in the 40 pt frame (unclipped).
      letter.apply(to: avatar)
      avatar.contentsGravity = .center
      avatar.masksToBounds = false
    }
    // Log out: `SettingsButton` (title font, 4 + 10 pt in, 2 pt above and below; secondary at 30 %).
    let ls = logOutLabel.intrinsicContentSize
    // Its word's width (not the rows' 88 pt): beside the email, every point goes to the address.
    let bs = CGSize(width: ls.width - 4 + 8 + 20, height: max(24, ls.height + 8))
    logOut.radius = 6
    logOut.color = Settings.buttonFill
    logOut.hoveredColor = Settings.buttonHoverFill
    logOut.frame = CGRect(x: bounds.width - 14 - bs.width, y: (bounds.height - bs.height) / 2, width: bs.width, height: bs.height)
    logOutLabel.frame = CGRect(x: (bs.width - ls.width) / 2, y: (bs.height - ls.height) / 2, width: ls.width, height: ls.height)
    // The two lines beside the avatar, 3 pt apart, centered on it.
    let lead = avatar.frame.maxX + 12
    let end = logOut.frame.minX - 8
    let ns = name.intrinsicContentSize
    method.textColor = Settings.secondaryText
    let ms = method.intrinsicContentSize
    // Always one line, so the row keeps its height: a long email (beside the member card) loses its middle first; the
    // sign-in method stays whole.
    email.maxWidth = max(40, end - lead - (ms.width - 2))
    let es = email.fittingSize
    let line2 = max(es.height, ms.height)
    let top = (bounds.height - ns.height - 3 - line2) / 2
    name.frame = CGRect(x: lead - 2, y: top, width: min(ns.width, max(0, end - lead + 4)), height: ns.height)
    email.frame = CGRect(x: lead, y: top + ns.height + 3 + (line2 - es.height) / 2, width: min(es.width, email.maxWidth ?? es.width), height: es.height)
    method.frame = CGRect(x: email.frame.maxX - 2, y: top + ns.height + 3 + (line2 - ms.height) / 2,
                          width: min(ms.width, max(0, end - email.frame.maxX + 2)), height: ms.height)
  }

  /// `AccountAvatar.tint(for:)`: one of the nine tag colors, picked by the email's hash, on NSColor.
  static func tint(for email: String) -> NSColor {
    let names = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "quick"]
    switch names[abs(DewAccount.Profile.strHash(email) % names.count)] {
    case "red": return .brandRed
    case "orange": return .brandOrange
    case "yellow": return Swatch.yellow
    case "green": return Swatch.green
    case "teal": return Swatch.teal
    case "purple": return .brandPurple
    case "pink": return Swatch.pink
    case "quick": return .labelColor
    default: return Swatch.blue.highlighted(.low)
    }
  }
}

/// Builds a settings page again when the time it shows says something else (`next`: seconds until then, nil for never),
/// while it's on screen. A change to what `next` reads (a new sync's time) times it again, and so do waking the Mac and
/// changing its clock, which a timer's wait doesn't follow; its window coming forward reads it again (Settings opened
/// once more while Dew was already in front). Kept alive by the page.
@MainActor
final class Refresher: NSObject {
  private weak var page: SettingsPage?
  private let next: () -> TimeInterval?
  private var timer: Timer?
  private nonisolated(unsafe) static var key: UInt8 = 0

  private init(page: SettingsPage, next: @escaping () -> TimeInterval?) {
    self.page = page
    self.next = next
  }

  static func start(_ page: SettingsPage, next: @escaping () -> TimeInterval?) {
    let refresher = Refresher(page: page, next: next)
    objc_setAssociatedObject(page, &key, refresher, .OBJC_ASSOCIATION_RETAIN)
    NSWorkspace.shared.notificationCenter.addObserver(refresher, selector: #selector(fire), name: NSWorkspace.didWakeNotification, object: nil)
    NotificationCenter.default.addObserver(refresher, selector: #selector(fire), name: .NSSystemClockDidChange, object: nil)
    NotificationCenter.default.addObserver(refresher, selector: #selector(windowCameForward), name: NSWindow.didBecomeKeyNotification, object: nil)
    refresher.arm()
  }

  private func arm() {
    timer?.invalidate()
    timer = nil
    guard page != nil else { return }
    let wait = withObservationTracking { next() } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.arm() }
    }
    guard let wait else { return }
    // Half a second past the change, so the label has moved when it's read. The timer holds the refresher only until
    // it fires: the page keeps it.
    let timer = Timer(timeInterval: wait + 0.5, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.fire() }
    }
    timer.tolerance = 0.5
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  @objc private func windowCameForward(_ note: Notification) {
    guard let page, let window = page.window, note.object as? NSWindow === window else { return }
    page.reload()
  }

  @objc private func fire() {
    guard let page else { return }
    if page.window != nil { page.reload() }
    arm()
  }
}

/// The account's picture, fetched once per address (`AsyncImage`).
@MainActor
enum AvatarImages {
  private static var images: [URL: CGImage] = [:]
  private static var loading: Set<URL> = []

  static func cached(_ url: URL) -> CGImage? { images[url] }

  static func load(_ url: URL, done: @escaping @MainActor (CGImage?) -> Void) {
    if let image = images[url] { return done(image) }
    guard !loading.contains(url) else { return }
    loading.insert(url)
    Task {
      let data = try? await URLSession.shared.data(from: url).0
      let image = data.flatMap { NSImage(data: $0) }?.cgImage(forProposedRect: nil, context: nil, hints: nil)
      loading.remove(url)
      if let image { images[url] = image }
      done(image)
    }
  }
}

/// The email as `AccountInfoRow(compact: true)` shows it: the value in the subtitle's gray; while hovered a 10 % gray fill
/// (r5) and a clipboard 5 pt after it (40 %), a click copies it and shows a ✓ for 1.5 s (fast snap).
@MainActor
final class CopyField: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let label = Label(labelWithString: "")
  private let icon = StillLayer()
  private let fill = StillLayer()
  private var hovering = false
  /// The hover as last laid out: only a change of it eases (on the fast snap).
  private var shownHovering: Bool?
  /// The clipboard's symbol as last laid out, nil while it's hidden: a new one, or showing or hiding it, crossfades (on a
  /// hover change).
  private var shownSymbol: String?
  private var copied = false
  private var tracking: NSTrackingArea?
  private var tip: ToolTip?
  /// The whole value, which a click copies, whatever is shown.
  private let text: String
  /// At most this wide (Account's line beside the member card): the name before "@" ends in "…" and "@domain" stays
  /// whole, shortened last (`AccountInfoRow.valueText`); nil: always whole.
  var maxWidth: CGFloat? { didSet { if maxWidth != oldValue { fit() } } }

  init(text: String, app: AppState? = nil) {
    self.text = text
    super.init(frame: .zero)
    tip = ToolTip(on: self, app: app, text: { "Copy" })  // `.dewToolTip("Copy")`
    wantsLayer = true
    fill.cornerRadius = 5
    fill.cornerCurve = .continuous
    layer?.addSublayer(fill)
    label.font = Settings.subtitleFont
    label.stringValue = text
    addSubview(label)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel("Copy \(text)")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var symbol: String { copied ? "checkmark" : hovering ? "clipboard.fill" : "clipboard" }

  private var glyph: SymbolImages.Rendered? {
    SymbolImages.image(symbol, pointSize: 10, weight: .medium, color: .secondaryLabelColor,
                      appearance: effectiveAppearance, scale: window?.backingScaleFactor ?? 2)
  }

  private var showsIcon: Bool { hovering || copied }

  /// As tall as the words, hovered or not: the clipboard (15 pt, a point taller than an 11 pt line) is centered on them and
  /// may stand past the field by half a point. Sized to it, the field grew as it showed, and the profile row, which
  /// centers its two lines on the field's height, moved the name up (design rule S4).
  override var fittingSize: NSSize {
    let ls = label.intrinsicContentSize
    let g = showsIcon ? (glyph?.size ?? .zero) : .zero
    return NSSize(width: ls.width - 4 + (showsIcon ? 5 + g.width : 0), height: ls.height)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    // Only when the hover changed: a theme switch or any other layout gives the new color at once, as does the first
    // layout.
    let hoverChanged = shownHovering.map { $0 != hovering } ?? false
    shownHovering = hovering
    let motion = hoverChanged ? AnimationPolicy.app(.fastSnap) : nil
    LayerMotion.replace(fill, "backgroundColor", to: NSColor.secondaryLabelColor.opacity(hovering ? 0.1 : 0).cgColor(in: appearance), animation: motion)
    fill.frame = bounds
    label.textColor = Settings.secondaryText
    let ls = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: (bounds.height - ls.height) / 2, width: ls.width, height: ls.height)
    let shows = showsIcon
    let g = shows ? glyph : nil
    let now = g == nil ? nil : symbol
    let opacity: CGFloat = hovering ? 0.4 : 0.2
    let icon = self.icon, size = bounds.size
    let place = {
      icon.isHidden = g == nil
      guard let g else { return }
      icon.contents = g.image
      icon.contentsScale = g.scale
      // On the pixel grid: centered, the 15 pt clipboard on the 14 pt line starts half a point up, soft at 1x.
      let y = ((size.height - g.size.height) / 2 * g.scale).rounded(.down) / g.scale
      icon.frame = CGRect(x: size.width - g.size.width, y: y, width: g.size.width, height: g.size.height)
    }
    // The clipboard coming (and filling) as it's hovered fades in on the hover's fast snap: the icon's layer fades in,
    // out (a copy of it as it showed) or across to the new symbol on the spring itself; the fill and the label keep
    // their own changes. The same symbol (the ✓) only moves its opacity.
    if let motion, now != shownSymbol {
      LayerMotion.crossfade(icon, animation: motion) {
        place()
        icon.opacity = Float(opacity)
      }
    } else {
      place()
      if g != nil { LayerMotion.set(icon, "opacity", to: opacity, animation: motion) }
    }
    shownSymbol = now
  }

  /// The shown words for `maxWidth`: the whole value when it fits, else the name before "@" cut with "…" (to "…@domain"),
  /// then the domain itself.
  private func fit() {
    func width(_ s: String) -> CGFloat {
      NSAttributedString(string: s, attributes: [.font: label.font ?? Settings.subtitleFont]).size().width
    }
    guard let maxWidth, width(text) > maxWidth else { return set(text) }
    let iconRoom = showsIcon ? 5 + (glyph?.size.width ?? 10) : 0
    let room = maxWidth - iconRoom
    if let at = text.lastIndex(of: "@"), at != text.startIndex {
      var local = String(text[..<at])
      let domain = String(text[at...])
      while !local.isEmpty, width(local + "…" + domain) > room { local.removeLast() }
      if !local.isEmpty || width("…" + domain) <= room { return set(local + "…" + domain) }
    }
    var cut = text
    while !cut.isEmpty, width(cut + "…") > room { cut.removeLast() }
    set(cut + "…")
  }

  private func set(_ shown: String) {
    guard label.stringValue != shown else { return }
    label.stringValue = shown
    needsLayout = true
  }

  private func resize() {
    if maxWidth != nil { fit() }
    let size = fittingSize
    frame.size = size
    superview?.needsLayout = true
    needsLayout = true
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    // Pointer action: none — the hover look
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(area)
    tracking = area
  }

  // Pointer action: none — the hover look
  override func mouseEntered(with event: NSEvent) { hovering = true; resize() }
  // Pointer action: none — the hover look
  override func mouseExited(with event: NSEvent) { hovering = false; resize() }
  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copied = true
    resize()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      self?.copied = false
      self?.resize()
    }
  }

  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(bounds, cursor: .pointingHand)
  }
}

/// The auto-sync tiles (`AutoSyncGrid` with `PrefGridTile`): Workspaces & Pages, Cookies, and a grayed-out Incognito
/// ("Never synced", 45 %), in a row of three 10 pt apart. A tile: its icon (28 pt), title (14 pt medium) and text
/// (light, gray), 10 pt in and 15 pt above and below, on the theme's background at 70 % with the accent at 40 % when
/// chosen (20 % while hovered), r10.
@MainActor
final class AutoSyncGrid: NSView {
  private let app: AppState
  private var tiles: [Tile] = []
  /// Round the grid: Settings' row padding (14 × 10) by default. The auto-sync modal's `AutoSyncGrid` has none, only its
  /// 1 pt inset (`.padding(1)`).
  var padding = NSSize(width: 14, height: 10)
  /// Between the tiles: `GridItem`'s default 8 pt, in Settings and the auto-sync modal alike; 10 pt is the rows'
  /// spacing, not the columns' (the modal's tiles had been 166 pt against the reference's 177).
  var columnSpacing: CGFloat = 8
  /// Each tile's narrowest width (`AutoSyncGrid.minimumTileWidth`: Settings › Account beside the member card passes less).
  private let minimumTileWidth: CGFloat
  static let defaultMinimumTileWidth: CGFloat = 150

  init(app: AppState, selection: AutoSyncOptions, idPrefix: String, minimumTileWidth: CGFloat = AutoSyncGrid.defaultMinimumTileWidth,
       select: @escaping (AutoSyncOptions) -> Void) {
    self.app = app
    self.minimumTileWidth = minimumTileWidth
    // Narrower than the sheet's: titles may wrap, so every tile keeps two lines for its title and two for its text, and
    // the rows line up.
    let lines: Int? = minimumTileWidth < Self.defaultMinimumTileWidth ? 2 : nil
    super.init(frame: .zero)
    for option in AutoSyncOptions.tiles {
      let tile = option.tile
      // Drawn glyphs (SettingsGlyphs.swift), never the emoji the tile's words come with (design rule I1).
      let icon = option.glyph.map(Tile.Icon.glyph) ?? .emoji(tile.icon)
      let view = Tile(app: app, icon: icon, title: tile.title, text: tile.text, lines: lines, selected: selection.contains(option)) {
        select(selection.toggling(option))
      }
      view.setAccessibilityIdentifier("\(idPrefix).\(tile.title)")
      ViewAnchors.tag(view, "\(idPrefix).\(tile.title)")
      tiles.append(view)
    }
    let incognito = Tile(app: app, icon: .glyph(.syncIncognito), title: "Incognito", text: "Never synced", lines: lines,
                         selected: false, action: nil)
    // Not a choice: its icon dimmed (and no hover), its words as the others' on the same tile (the whole tile faded read as
    // missing, dimmed words as broken).
    incognito.contentOpacity = 0.45
    incognito.setAccessibilityIdentifier("\(idPrefix).Incognito")
    ViewAnchors.tag(incognito, "\(idPrefix).Incognito")
    tiles.append(incognito)
    for t in tiles { addSubview(t) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The row's height at `width` (the row padding, 14 × 10, and the grid's 1 pt inset).
  func height(width: CGFloat) -> CGFloat {
    let w = tileWidth(width)
    return padding.height + 1 + (tiles.map { $0.height(width: w) }.max() ?? 0) + 1 + padding.height
  }

  private func tileWidth(_ width: CGFloat) -> CGFloat {
    max(minimumTileWidth, (width - 2 * padding.width - 2 - CGFloat(tiles.count - 1) * columnSpacing) / CGFloat(tiles.count))
  }

  override func layout() {
    super.layout()
    let w = tileWidth(bounds.width)
    let h = tiles.map { $0.height(width: w) }.max() ?? 0
    for (k, t) in tiles.enumerated() {
      // Each tile's edges on the pixel grid (233, 232, 233 pt where the share is 232.67).
      let scale = window?.backingScaleFactor ?? 2
      let minX = padding.width + 1 + CGFloat(k) * (w + columnSpacing)
      let left = (minX * scale).rounded() / scale, right = ((minX + w) * scale).rounded() / scale
      t.frame = CGRect(x: left, y: padding.height + 1, width: right - left, height: h)
    }
  }

  @MainActor
  final class Tile: NSView {
    /// Takes the first click into a window that isn't key (`StandardButton`'s note).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// Enabled to VoiceOver while it's a choice (Incognito, never a choice, reads disabled), and pressable.
    override func isAccessibilityEnabled() -> Bool { action != nil }
    override func accessibilityPerformPress() -> Bool { guard let action else { return false }; action(); return true }
    /// An emoji, Dew's own symbol, or a drawn glyph (`SettingsGlyphs.swift`) that springs out while the tile is hovered.
    enum Icon { case emoji(String), image(String), glyph(SpecialWorkspaceGlyph) }
    private let app: AppState
    private let selected: Bool
    private let action: (() -> Void)?
    private let icon = StillLayer()
    /// A `.glyph` icon's drawing (made on its first layout).
    private var spring: SpringGlyph?
    /// The accent over the background while chosen or hovered.
    private let tint = StillLayer()
    private let iconSpec: Icon
    private let title = WrapLabel(wrappingLabelWithString: "")
    private let text = WrapLabel(wrappingLabelWithString: "")
    /// Set: the title and the text each take this many lines in every tile, kept free when they need fewer (the title a
    /// point smaller), so the texts under titles of different lengths share a line (`PrefGridTile.titleLines`).
    private let lines: Int?
    private var hovering = false
    /// Short hover-intent wait before springing the tile's drawn glyph open on hover.
    private let hoverIntent = HoverIntent(delay: HoverIntentTiming.reaction)
    /// The icon's opacity (Incognito, never a choice: 45 %), the tile and its words as every other's.
    var contentOpacity: CGFloat = 1 { didSet { if contentOpacity != oldValue { needsLayout = true } } }
    private var tracking: NSTrackingArea?
    /// The background and accent, read while in a window (layout reads only these): the auto-sync modal's tiles had
    /// nothing observing the palette.
    private let colorFeed = PaletteFeed()

    init(app: AppState, icon: Icon, title: String, text: String, lines: Int? = nil, selected: Bool, action: (() -> Void)?) {
      self.app = app
      self.lines = lines
      self.selected = selected
      self.action = action
      iconSpec = icon
      super.init(frame: .zero)
      hoverIntent.onChange = { [weak self] _ in self?.needsLayout = true }
      wantsLayer = true
      layer?.cornerRadius = 10
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = true
      tint.actions = ["bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(tint)
      self.icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
      layer?.addSublayer(self.icon)
      DewType.track(self.title, lines == nil ? 14 : 13, weight: .medium)
      if let lines {
        self.title.maximumNumberOfLines = lines
        self.text.maximumNumberOfLines = lines
        // `.lineLimit(lines)`: words past the kept lines end in "…".
        self.title.cell?.truncatesLastVisibleLine = true
        self.text.cell?.truncatesLastVisibleLine = true
      }
      self.title.alignment = .center
      self.title.stringValue = title
      // `wrappingLabelWithString` makes a selectable field: a press on the words (the tile's middle, where a click
      // lands) started a text selection that kept the mouse-up, so the tile never toggled.
      // The tile is a button: its words aren't selectable, and the whole tile takes the click (`hitTest`).
      self.title.isSelectable = false
      addSubview(self.title)
      DewType.track(self.text, NSFont.systemFontSize, weight: .light)
      self.text.alignment = .center
      self.text.stringValue = text
      self.text.isSelectable = false
      addSubview(self.text)
      setAccessibilityRole(.button)
      setAccessibilityElement(true)
      // Its name is its label's texts in order: an emoji icon's emoji, the title, the line under it ("Workspaces & Pages,
      // Same on every Mac"; "Incognito, Never synced").
      var words: [String] = []
      if case .emoji(let emoji) = icon { words.append(emoji) }
      words += [title, text].filter { !$0.isEmpty }
      setAccessibilityLabel(words.joined(separator: ", "))
      // `.accessibilityAddTraits(.isSelected)`.
      setAccessibilitySelected(selected)
      Pointer.button(self) { [weak self] in self?.action != nil }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// The whole tile takes the press, as a button does: its labels never do.
    override func hitTest(_ point: NSPoint) -> NSView? {
      // `point` is in the superview's points, as `frame`.
      !isHidden && frame.contains(point) ? self : nil
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      colorFeed.follow(self, app: app)
      if window == nil {
        hovering = false
        hoverIntent.reset()
        spring?.stop()
      }
    }

    override func viewDidHide() {
      super.viewDidHide()
      hovering = false
      hoverIntent.reset()
      spring?.stop()
    }

    func height(width: CGFloat) -> CGFloat {
      let inner = NSSize(width: width - 20 + 4, height: .greatestFiniteMagnitude)
      return 15 + 28 + 8 + titleHeight(inner) + 8 + textHeight(inner) + 15
    }

    /// Its lines' height, `lines` of them when kept (`.lineLimit(_:reservesSpace: true)`): as tall as that many lines of
    /// its own text take (never shorter than the words, which a field would cut to one line).
    private func titleHeight(_ inner: NSSize) -> CGFloat { keptHeight(title, inner) }
    private func textHeight(_ inner: NSSize) -> CGFloat { keptHeight(text, inner) }

    private func keptHeight(_ label: NSTextField, _ inner: NSSize) -> CGFloat {
      let own = ceil(label.sizeThatFits(inner).height)
      guard let lines, let font = label.font else { return own }
      let probe = NSTextField(wrappingLabelWithString: Array(repeating: "Wg", count: lines).joined(separator: "\n"))
      probe.font = font
      return max(own, ceil(probe.sizeThatFits(NSSize(width: 1000, height: CGFloat.greatestFiniteMagnitude)).height))
    }

    override func layout() {
      super.layout()
      let appearance = effectiveAppearance
      let scale = window?.backingScaleFactor ?? 2
      layer?.backgroundColor = colorFeed.colors.background.opacity(0.7).cgColor(in: appearance)
      icon.opacity = Float(contentOpacity)
      tint.frame = bounds
      tint.backgroundColor = colorFeed.colors.accent.opacity(selected ? 0.4 : hovering ? 0.2 : 0).cgColor(in: appearance)
      // The icon at its own size, centered in a 28 pt line.
      var image: CGImage?
      var size = CGSize.zero
      var symbol: SymbolImages.Rendered?
      if case .glyph = iconSpec {} else { spring?.layer.isHidden = true }
      switch iconSpec {
      case let .glyph(glyph):
        // Drawn like the sidebar's own tiles, springing out while hovered (a choice): a 32 pt square centered on the icon's
        // 28 pt line, so the drawing (its 24 pt design keeps a margin) comes out as big as the emoji it replaced.
        let drawing: SpringGlyph
        if let spring { drawing = spring } else {
          drawing = SpringGlyph()
          layer?.addSublayer(drawing.layer)
          spring = drawing
        }
        drawing.layer.isHidden = false
        let frame = Pixel.origin(CGRect(x: (bounds.width - 32) / 2, y: 15 - 2, width: 32, height: 32), scale: scale)
        // Its ink at the content's opacity (the drawing sets its own layer's).
        drawing.show(glyph, open: hoverIntent.isActive && hovering && action != nil, frame: frame, color: NSColor.labelColor.opacity(contentOpacity),
                     appearance: appearance, scale: scale, host: self)
      case let .emoji(glyph):
        let string = NSAttributedString(string: glyph, attributes: [.font: DewType.font(28)])
        image = Raster.draw(size: string.size(), scale: scale, appearance: appearance) { string.draw(at: .zero) }
        size = Raster.size(string.size(), scale: scale)
      case let .image(name):
        // `IconGlyph`'s `.custom`: Dew's own symbol at the font's 28 pt, never scaled to the line, so the hat and
        // glasses come out as wide as the emoji beside them. Squeezing the symbol's whole image to 28 pt tall drew its
        // glyph about three quarters as big.
        if let rendered = SymbolImages.image(name, pointSize: 28, color: NSColor.labelColor, appearance: appearance, scale: scale) {
          symbol = rendered
        } else if let ns = DewImage.nsImage(named: name) {
          let drawn = CGSize(width: 28 * ns.size.width / max(1, ns.size.height), height: 28)
          image = Raster.draw(size: drawn, scale: scale, appearance: appearance) {
            Tint.draw(ns, in: NSRect(origin: .zero, size: drawn), color: NSColor.labelColor)
          }
          size = Raster.size(drawn, scale: scale)
        }
      }
      if let symbol {
        // Centered in the 28 pt line, on a pixel.
        icon.frame = CGRect(origin: symbol.origin(centeredIn: CGRect(x: 0, y: 15, width: bounds.width, height: 28), scale: scale),
                            size: symbol.size)
        symbol.apply(to: icon)
      } else {
        icon.contents = image
        icon.contentsScale = scale
        // Centered in the 28 pt line, on a pixel.
        icon.frame = Pixel.origin(CGRect(x: (bounds.width - size.width) / 2, y: 15 + (28 - size.height) / 2, width: size.width, height: size.height),
                                  scale: scale)
      }
      let inner = NSSize(width: bounds.width - 20 + 4, height: .greatestFiniteMagnitude)
      title.textColor = .labelColor
      text.textColor = .secondaryLabelColor
      // Kept lines: the words at the top of their room.
      let th = titleHeight(inner), xh = textHeight(inner)
      let tw = ceil(title.sizeThatFits(inner).height), xw = ceil(text.sizeThatFits(inner).height)
      title.frame = CGRect(x: 8, y: 15 + 28 + 8, width: inner.width, height: tw)
      text.frame = CGRect(x: 8, y: 15 + 28 + 8 + th + 8, width: inner.width, height: xw)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      guard action != nil else { return }
      if let tracking { removeTrackingArea(tracking) }
      // Pointer action: none — the hover look
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    // Pointer action: none — the hover look
    override func mouseEntered(with event: NSEvent) {
      hovering = true
      hoverIntent.setHovering(true)
      needsLayout = true
    }
    // Pointer action: none — the hover look
    override func mouseExited(with event: NSEvent) {
      hovering = false
      hoverIntent.setHovering(false)
      needsLayout = true
    }
    // Pointer action: none — a button
    override func mouseDown(with event: NSEvent) {}
    // Pointer action: none — a button
    override func mouseUp(with event: NSEvent) {
      guard let action, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
      action()
    }
  }
}

/// Settings › Account with the member card (`AccountPreferencesView.memberCard`): signed in with a user id, the card
/// stands on the left, centered on the page's groups beside it (a group's spacing away), the Share, Copy and Save buttons
/// 12 pt under it; otherwise the page alone.
@MainActor
final class AccountCardPage: NSView {
  private let app: AppState
  private let env: CommandEnvironment
  private let account: DewAccount
  private let page: SettingsPage
  private var column: AccountCardColumn?
  private var observation: StateObservation?

  init(app: AppState, env: CommandEnvironment, account: DewAccount, page: SettingsPage) {
    self.app = app
    self.env = env
    self.account = account
    self.page = page
    super.init(frame: .zero)
    addSubview(page)
    observation = StateObservation(value: { [weak self] in self.flatMap { Self.shown($0.account) } }, changed: { [weak self] _ in self?.sync() })
    sync()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private static func shown(_ account: DewAccount) -> MemberCardView.Content? {
    guard let card = AccountPreferences.cardProfile(account) else { return nil }
    return .init(name: MemberCard.name(for: card.profile), memberSince: card.profile.createdAt, look: MemberMascot.look(for: card.userID))
  }

  private func sync() {
    let content = Self.shown(account)
    if let content {
      if let column {
        column.card.update(content)
      } else {
        let made = AccountCardColumn(app: app, env: env, content: content)
        addSubview(made)
        column = made
      }
    } else if let column {
      column.removeFromSuperview()
      self.column = nil
    }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard let column else {
      page.frame = bounds
      return
    }
    let width = MemberCard.size.width
    let x = width + Settings.groupSpacing
    page.frame = CGRect(x: x, y: 0, width: max(0, bounds.width - x), height: bounds.height)
    // The card and its buttons centered on the groups beside them (their cards' top to their last card's bottom), never
    // above the first card's top; level with it when the groups are shorter.
    let groups = min(page.contentHeight(width: page.frame.width), bounds.height) - AccountCardColumn.top
    column.offset = max(0, floor((groups - AccountCardColumn.blockHeight) / 2))
    column.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
  }
}

/// The card and its three buttons (`AccountPreferencesView.memberCard`): the Settings rows' own bordered buttons (Log
/// out's look), icons only (13 pt medium in a 16 pt box, 6 pt all round: 28 pt squares), 8 pt apart, each named in its
/// tooltip. Share opens the share menu from its button with the card as a named PNG; Copy puts it on the clipboard;
/// Save puts it where downloads go ("Ask each time": a save panel in Downloads). The picture is in this window's look.
@MainActor
final class AccountCardColumn: NSView {
  private let app: AppState
  private let env: CommandEnvironment
  let card: MemberCardView
  private var buttons: [StandardButton] = []
  private var tips: [ToolTip] = []

  init(app: AppState, env: CommandEnvironment, content: MemberCardView.Content) {
    self.app = app
    self.env = env
    card = MemberCardView(content: content, idPrefix: "account", tracksWholeArea: false)
    super.init(frame: .zero)
    addSubview(card)
    ViewAnchors.tag(card, "account.memberCard")
    for (symbol, label, id, action) in [
      ("square.and.arrow.up", "Share your member card", "account.card.share", { [weak self] in self?.share() }),
      ("doc.on.doc", "Copy your member card", "account.card.copy", { [weak self] in self?.copy() }),
      ("arrow.down.to.line", "Save your member card", "account.card.download", { [weak self] in self?.download() }),
    ] as [(String, String, String, () -> Void)] {
      let button = StandardButton()
      let glyph = NSImageView()
      glyph.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
      glyph.contentTintColor = .labelColor
      button.content.addSubview(glyph)
      button.color = Settings.buttonFill
      button.hoveredColor = Settings.buttonHoverFill
      button.action = action
      button.setAccessibilityLabel(label)
      button.setAccessibilityIdentifier(id)
      ViewAnchors.tag(button, id)
      tips.append(ToolTip(on: button, app: app, text: { label }))
      addSubview(button)
      buttons.append(button)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  /// The first card's top on the page beside it (a first card with no label starts 6 pt lower: `SettingsPage.layout`), and
  /// the card with its buttons under it (12 pt, then 28 pt squares).
  static let top: CGFloat = 4 + 6
  static var blockHeight: CGFloat { MemberCard.size.height + 12 + 28 }
  /// How far below `top` the card stands, centering it on the groups beside it (`AccountCardPage`).
  var offset: CGFloat = 0 { didSet { if offset != oldValue { needsLayout = true } } }

  override func layout() {
    super.layout()
    card.frame = CGRect(x: 0, y: Self.top + offset, width: MemberCard.size.width, height: MemberCard.size.height)
    let side: CGFloat = 28
    let row = CGFloat(buttons.count) * side + CGFloat(buttons.count - 1) * 8
    var x = (bounds.width - row) / 2
    for button in buttons {
      // 12 between the card and its buttons: 4 + 424 + 12 + 28 = 468 fits the 470 pt page.
      button.frame = CGRect(x: x, y: card.frame.maxY + 12, width: side, height: side)
      if let glyph = button.content.subviews.first {
        glyph.frame = CGRect(x: (side - 16) / 2, y: (side - 16) / 2, width: 16, height: 16)
      }
      x += side + 8
    }
  }

  private var dark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

  private func png() -> Data? { MemberCard.png(card.content, dark: dark, logo: SetupLogo.image()) }

  /// The picture on the clipboard, as a PNG and an image, for pasting into a message or a doc.
  private func copy() {
    guard let png = png(), let image = NSImage(data: png) else { return failed(nil, verb: "copy") }
    let board = NSPasteboard.general
    board.clearContents()
    guard board.writeObjects([image]), board.setData(png, forType: .png) else { return failed(nil, verb: "copy") }
    env.context.showToast(ToastRequest(title: "Copied your member card", icon: "doc.on.doc", sentiment: .positive))
  }

  /// The share menu from the Share button, with the card as a named PNG file.
  private func share() {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Dew member card", isDirectory: true)
    let url = folder.appendingPathComponent(MemberCard.fileName(for: card.content.name))
    do {
      guard let png = png() else { throw CocoaError(.fileWriteUnknown) }
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try png.write(to: url, options: .atomic)
    } catch {
      return failed(error, verb: "share")
    }
    guard let anchor = buttons.first else { return }
    NSSharingServicePicker(items: [url]).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
  }

  /// Saved where downloads go (Settings › General › Save downloads to); "Ask each time" asks where, starting in Downloads.
  private func download() {
    guard let png = png() else { return failed(CocoaError(.fileWriteUnknown)) }
    let fileName = MemberCard.fileName(for: card.content.name)
    let url: URL
    // A folder that's gone (moved, an unplugged drive) asks too.
    if let folder = env.context.downloadsFolder, FileManager.default.fileExists(atPath: folder.path) {
      url = MemberCard.freeURL(in: folder, fileName: fileName)
    } else {
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.png]
      panel.nameFieldStringValue = fileName
      panel.directoryURL = Preferences.defaultDownloadsFolder
      guard panel.runModal() == .OK, let chosen = panel.url else { return }
      url = chosen
    }
    do {
      try png.write(to: url, options: .atomic)
    } catch {
      return failed(error)
    }
    env.context.showToast(ToastRequest(title: "Saved your member card", subtitle: url.lastPathComponent, icon: "arrow.down.circle",
                                       sentiment: .positive, revealURL: url))
  }

  private func failed(_ error: Error?, verb: String = "save") {
    env.context.showToast(ToastRequest(title: "Couldn't \(verb) your member card", subtitle: error?.localizedDescription,
                                       icon: "exclamationmark.triangle.fill", sentiment: .negative))
  }
}
