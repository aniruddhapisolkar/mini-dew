import Foundation
import GRDB
import Observation
import os

/// Live sync: while auto-sync's Workspaces & Pages tile is on and the account is
/// signed in, this Mac's edits go up as records about a second after they're made (URLs, titles, icons, history and
/// cookies at most every 2 minutes), and the other Macs' come down as soon as the doorbell rings (or the next poll,
/// without a WebSocket). A new Mac gets everything from the records.
///
/// Changes are found from the edits the session store writes (`LiveSyncTap`): each batch's items are compared with the
/// server's rows, and what differs is pending. The state (`LiveSyncLedger`) is kept in memory and written in the batch's
/// transaction. One sync runs at a time: push what's pending, take in the rows the server answers with, apply them.
@MainActor
@Observable
public final class LiveSyncService: LiveSyncTap {
  public private(set) var isActive = false
  /// Last time a push or a pull went through.
  public private(set) var lastSynced: Date?
  public private(set) var lastError: String? { didSet { repickPoll() } }
  /// The account syncs with a newer format than this Dew's (`LiveUpdateRequired`, or the doorbell's `format`): nothing
  /// goes up or comes down until Dew is updated (a new launch tries again). This Mac's changes wait in its ledger. For
  /// that account only: turning sync off and on, or signing in to it again, keeps it; another account's sync starts
  /// fresh.
  public var updateRequired: Bool { pausedAccount != nil && pausedAccount == accountID }
  /// The account sync stopped for (`updateRequired`).
  private var pausedAccount: UUID?
  /// Called once, as sync stops for an update (the app shows a notice; Settings › Account says so with Update Dew).
  @ObservationIgnored public var onUpdateRequired: (@MainActor () -> Void)?
  /// Told when another Mac's Clear history comes in (suggestions forget what they saw too, c1).
  @ObservationIgnored public var onHistoryCleared: (@MainActor () -> Void)?
  /// Told once a row another Mac wrote comes in: the account has another Mac (suggestions about other Macs, c2).
  @ObservationIgnored public var onAnotherMac: (@MainActor () -> Void)?
  /// This Mac's extensions met the account's (`LiveSyncState.webextJoined`), with the account's defaults applied: what
  /// waited for them (Dew's own ad blocker's install, `ExtensionsSystem.installDewAdBlocker`) goes on.
  @ObservationIgnored public var onExtensionsJoined: (@MainActor () -> Void)?
  /// Live sync is on and this Mac's extensions haven't met the account's yet: the account's default ad blocker may still
  /// be on its way (Dew's own ad blocker waits for it, so it never installs over an account's "off").
  /// Also before it has started, when it's about to (sync is on for this account: `refresh` starts it).
  public var awaitsAccountExtensions: Bool {
    guard sources.extensions != nil else { return false }
    let wanted = !isStopped && account.ownsOpenData && sync?.autoSync.contains(.session) == true && sync?.currentAccountID != nil
    guard isActive || wanted else { return false }
    return !(ledger?.state.webextJoined ?? false)
  }
  /// The WebSocket doorbell answers (else polling).
  public private(set) var isDoorbellConnected = false { didSet { repickPoll() } }

  public let account: DewAccount
  public let api: DewAPIClient
  public let config: DewBackendConfig
  @ObservationIgnored public weak var sync: SyncService?
  public private(set) var sources: LiveSyncSources
  public var library: BrowserLibrary { sources.library }
  /// Where the state is saved and the model's changes come from (nil: kept in memory only, in tests).
  @ObservationIgnored public let session: SessionStore?
  @ObservationIgnored public let history: HistoryStore?
  /// The engine's cookies (nil: cookies don't sync).
  @ObservationIgnored public var cookies: LiveCookies?

  /// Before pages or favorites leave the model; before workspaces do; whether a page has a document here.
  @ObservationIgnored public var willRemoveTabs: (@MainActor ([BrowserTab]) -> Void)?
  @ObservationIgnored public var willRemoveWorkspaces: (@MainActor ([Workspace]) -> Void)?
  @ObservationIgnored public var isLoaded: (@MainActor (BrowserTab) -> Bool)?
  /// After applying the library changes, before any suspension for cookie I/O.
  @ObservationIgnored public var didChangeWorkspaceProfiles: (@MainActor (Set<UUID>) -> Void)?
  /// After the other Macs' changes went in (the app refreshes windows, timers, site settings, the history index).
  @ObservationIgnored public var didApply: (@MainActor (LiveSyncApplySummary) -> Void)?
  /// Another Mac's agent thread comes here: kept with its chat's tab in the hub (`BrowserActions.openAgentThread`).
  /// Without it (tests), the thread is kept without a tab.
  @ObservationIgnored public var openAgentThread: (@MainActor (AgentThread) -> Void)?
  /// An agent thread deleted or taken back on another Mac goes here, with its tab, folder and pages
  /// (`BrowserActions.deleteAgentThread`, not retired again here). Without it, the thread alone goes.
  @ObservationIgnored public var deleteAgentThread: (@MainActor (UUID) -> Void)?
  /// One of this Mac's threads archived (a date) or brought back (nil) on another Mac: through its archive here
  /// (`BrowserActions.archiveAgentThreads`), keeping the synced time. Without it, the time alone is written.
  @ObservationIgnored public var archiveAgentThread: (@MainActor (UUID, Date?) -> Void)?
  /// A reply typed on another Mac to one of this Mac's Dew Agent threads: asked as a new question through Dew Agent's guards
  /// here. What became of it. Its third argument says whether it may still be asked: called right before
  /// Dew Agent is asked, after every wait (this account's sync, the claim, the thread, its privacy).
  @ObservationIgnored public var onRemoteDewAgentQuestion: (@MainActor (AgentThread, AgentThreadEvent, @escaping @MainActor () -> Bool) async
    -> AgentDeliveryResult)?
  /// A reply typed on another Mac to one of this Mac's outside agents' threads: on the same one path as a reply typed
  /// here: a run Dew started, else the thread's bound conversation (T3
  /// Code), else `pull` (`BrowserLibrary.deliverRemoteReply`). What became of it; `.sending` while a run still has it
  /// unconfirmed (its run says the rest). Its third argument is live sync's check, called right before it goes. Without
  /// it (tests), the reply is pull.
  @ObservationIgnored public var onRemoteOutsideReply: (@MainActor (AgentThread, AgentThreadEvent, @escaping @MainActor () -> Bool) async
    -> AgentDeliveryResult)?
  /// Replies handed to a run here in this launch and still unconfirmed (`.sending`, or `.queued` for after its turn): its
  /// run settles them, so they aren't taken for ones cut off by a quit. Not kept: after a relaunch, a claimed `sending` reply is in doubt.
  @ObservationIgnored private var withRunHere: Set<UUID> = []
  /// An answer typed on another Mac to a question one of this Mac's agents asks (`dew ask-human`, by `requestID`): given
  /// to it if the question is still open here (the first answer wins).
  @ObservationIgnored public var onRemoteAnswer: (@MainActor (AgentThread, AgentThreadEvent) -> AgentDeliveryResult)?
  /// Shows the join's question (`LiveJoinQuestion`), or takes it away (nil). Without it, a join combines.
  @ObservationIgnored public var asksJoin: (@MainActor (LiveJoinQuestion?) -> Void)?
  /// A join waits for `answerJoin` (this Mac and the account both have a session).
  public private(set) var joinQuestion: LiveJoinQuestion?
  /// The question is open and not answered yet (an answer's sync may still be on its way).
  public var awaitsJoinAnswer: Bool { joinQuestion != nil && joinAnswer == nil }
  /// Where "Use your account's session" backs up the database first (nil: next to it, in `Backups`).
  @ObservationIgnored public var backupDirectory: URL?
  /// The answer, for the join of this ledger and epoch only (another epoch's account asks again).
  @ObservationIgnored private var joinAnswer: (ledger: ObjectIdentifier, epoch: Int?, choice: LiveJoinChoice)?
  /// The question was shown on this object: the sync that follows doesn't show it again (a relaunch, an account switch
  /// or "Sync now" does).
  @ObservationIgnored private var joinAsked = false
  /// After another Mac's "Reset account", how long this Mac waits for the account to have a session before it asks
  /// anyway, with "Your account: empty" (the resetting Mac may never come back).
  nonisolated static let resetWait: TimeInterval = 600
  /// "Sync now" during that wait: ask now.
  @ObservationIgnored private var askWhileEmpty = false
  /// `resettingAccount` calls on this object (one during the first sync isn't taken for an old note).
  @ObservationIgnored private var resetMarks = 0
  /// Answers from the server (pulls and pushes) on this object: a note is only judged stale after one.
  @ObservationIgnored private var serverAnswers = 0

  @ObservationIgnored public var urgentDelay: Duration = .seconds(1)
  @ObservationIgnored public var ambientDelay: Duration = .seconds(120)
  @ObservationIgnored public var pollInterval: Duration = .seconds(30)
  /// How often the poll looks while it rests (`pollRests`): a net for a reason to poll that began without a change
  /// picking it up (`repickPoll`). Five minutes: such a miss is caught well before anyone would wonder, at a tenth of the
  /// 30-second poll's wakeups.
  @ObservationIgnored public var restingPollInterval: Duration = .seconds(300)
  /// How often the cookies are read for changes (they have no change notification).
  @ObservationIgnored public var cookieInterval: Duration = .seconds(300)
  /// Whether the doorbell may be used (tests and the mock poll).
  @ObservationIgnored public var usesDoorbell = true
  /// How many of `AppDatabase.learnedRecordSets` this build applies (`LiveSyncLedger.load`): fewer only in tests, as an
  /// older build.
  @ObservationIgnored public var learnedRecords = AppDatabase.learnedRecordSets.count
  @ObservationIgnored public var now: () -> Date = Date.init

  @ObservationIgnored public private(set) var ledger: LiveSyncLedger?
  public var state: LiveSyncState { ledger?.state ?? LiveSyncState() }
  @ObservationIgnored private var accountID: UUID?
  @ObservationIgnored private var running = false
  /// The sync running now (`stop()` cancels it, and its requests).
  @ObservationIgnored private var syncTask: Task<Void, Never>?
  /// The sync `stop()` canceled, until it has ended (`finished()`).
  @ObservationIgnored private var stoppedTask: Task<Void, Never>?
  /// Its data closed (`stop()`): live sync never runs again on this object.
  @ObservationIgnored private var isStopped = false
  /// A sync is running, or live sync is starting (tests wait for it).
  public var isSyncing: Bool { running || (isActive && ledger == nil) }
  @ObservationIgnored private var runAgain = false
  @ObservationIgnored private var pushTask: Task<Void, Never>?
  @ObservationIgnored private var pushDue: ContinuousClock.Instant?
  @ObservationIgnored private var pollTask: Task<Void, Never>?
  @ObservationIgnored private var cookieTask: Task<Void, Never>?
  /// Initial `syncNow()` completed for the active session, so server cookies landed before local cookie polling starts.
  @ObservationIgnored private var initialSyncDone = false
  /// This launch's first exchange is in (pushed and pulled to the end): favorites and remaps under their keys from before
  /// format 1 may move now (`LiveSyncNames`). Before it, this Mac's copy of the server's rows can be days old, and a move
  /// made from it would bring back what other Macs changed or removed meanwhile.
  @ObservationIgnored private var movesReady = false
  /// The sync format this Mac's records go up in (`LiveSyncState.wireFormat`): 0 until the server says it knows 1, and
  /// never above what this Dew reads.
  private var wire: Int { min(ledger?.state.wireFormat ?? 0, LiveSyncFormat.current) }
  /// Sites whose cookies the person cleared on purpose in this run (Preferences › Websites › Clear data), by cookie record
  /// key, with the number of that clear (`clears`). The first cookie check that starts reading after it marks the site's
  /// empty set `cleared` (`websiteDataCleared`). Never kept: a relaunch, or another account, starts with none.
  @ObservationIgnored private var clearedHere: [String: Int] = [:]
  @ObservationIgnored private var clears = 0
  /// Cookie sets of this Mac's that are written all the same (record keys, until written): the ones the server refused as
  /// part of a wipe (`live.ts` `cookieWipe`), which come back whole over whatever the sites set here since (a page
  /// restored at launch, signed out); and the account's sets a fresh join brings to data with no sync state (signed in
  /// again after Remove from this Mac: the device id is the Mac's, so they're marked this Mac's, but its engine has none
  /// of them).
  @ObservationIgnored private var cookieRestores = Set<String>()
  @ObservationIgnored private var cookiePreferenceVersion = 0
  @ObservationIgnored private var doorbell: ConvexDoorbell?
  /// Visits waiting to go up (the next push sends them).
  @ObservationIgnored private var visitsPending = true
  /// Visits or cleared ranges taken in since the last apply (the app refreshes history views).
  @ObservationIgnored private var historyTaken = false
  /// This sync took in every row the server had (a pull reached the end): Shelves can meet the account's, and a bookmark
  /// row whose folder is on neither this Mac nor the server moves instead of waiting for it.
  @ObservationIgnored private var caughtUp = false
  /// Since when Shelves have waited to meet the account's for another Mac's first upload to finish (this launch).
  @ObservationIgnored private var shelvesWaitSince: Double?
  /// "Sync now" during that wait: the next sync meets whatever the account has.
  @ObservationIgnored private var meetShelvesNow = false
  /// A sync when that wait ends (an idle Mac has no other sync to notice it).
  @ObservationIgnored private var shelvesWaitTask: Task<Void, Never>?
  /// When the backup before meeting last failed: tried again an hour later, not with every sync (each copies the whole
  /// database).
  @ObservationIgnored private var shelvesBackupFailed: Double?

  // MARK: Encrypted history

  /// This Mac seals the account's history (`sync.encryptedHistory`): the first Mac to sync with it on makes the
  /// account's key. Off for everyone until another Mac can approve a new one. An account another Mac sealed is
  /// read and written sealed either way.
  @ObservationIgnored public var sealsHistory = false
  /// Where this Mac keeps the account's key (nil: never sealed here, in tests that don't seal).
  @ObservationIgnored public var keyStore: (any SyncKeyStore)?
  /// The key iCloud Keychain's copy was last found or written as this launch (nothing to do again for it).
  @ObservationIgnored private var iCloudCopy: String?
  /// A key made or sent again here this launch (`sealHistoryIfDue`), or confirmed by this launch's server answers (a sync
  /// caught up in the account's epoch, `keyConfirmedThisLaunch`): only such a key replaces a different iCloud copy. A Mac
  /// that relaunches with an old epoch's key, before it learns of a reset, has neither, so never overwrites the new one.
  @ObservationIgnored private var keyMadeHere: String?
  @ObservationIgnored private var keyConfirmedThisLaunch: String?
  /// This Mac's copy of the account's key.
  @ObservationIgnored private var historyKey: SyncKey? { didSet { hasHistoryKey = historyKey != nil; noteConfirmed() } }
  public private(set) var hasHistoryKey = false { didSet { repickPoll() } }
  /// The key this Mac holds, by its fingerprint (a restore names it: `restoreVersion`).
  var heldKeyID: String? { historyKey?.id }
  /// The key the account's history is sealed with (`synckey/account`'s `keyId`, kept in the state); nil: readable.
  public private(set) var accountKeyID: String? { didSet { repickPoll() } }
  /// When the account's current recovery code was made, once the server has it under the account's key; nil: none
  /// for its key, or not saved yet (offline, or on its way).
  public private(set) var recoveryMade: Date?
  /// A recovery code made here is on its way to the server (offline, or the push not answered yet): "Saving", not "Not
  /// made yet".
  public private(set) var recoverySaving = false
  /// The account live sync runs for (its settings, as the recovery code nudge's, are kept per account).
  public var syncedAccountID: UUID? { accountID }
  /// A recovery code can be made: this Mac has the account's key and the server has confirmed it's the account's
  /// (`sealsRecords`, kept observable for the page and the nudge).
  public private(set) var canMakeRecoveryCode = false

  /// The account's history is sealed and this Mac can't read it yet: its own visits wait, the other Macs' aren't shown.
  public var needsHistoryKey: Bool { accountKeyID != nil && !hasHistoryKey }
  /// This Mac is waiting for the key: it needs it and has asked the account's other Macs (or found it can't yet: the
  /// hour's asks used). Not while a join's first download is still under way, though the key's record came early in it:
  /// iCloud Keychain's copy is looked for at its end, and the ask goes only if that has none.
  public var waitsForKey: Bool { needsHistoryKey && keyRequests.hasAsked }
  /// The server switched encrypted sync on for this account (`seal` in its answers; account by
  /// account): this Mac makes the account's key when it has none, as with `sealsHistory`.
  @ObservationIgnored public private(set) var serverSeals = false { didSet { noteEncryption() } }
  /// What the server says about turning encrypted sync on (`GET /v1/sync/encryption`): asked once a launch after the
  /// first sync that caught up, then once a day, and when it's turned on. Nil: not asked yet.
  public private(set) var encryption: DewAPIClient.EncryptionStatus? { didSet { noteEncryption() } }
  @ObservationIgnored private var encryptionAsked: Date?
  /// The account is encrypted, or about to be: switched on (by the server, this Mac or the rollout), sealed, or its key
  /// known here. Kept observable for Settings' row and the nudge.
  public private(set) var encryptionOn = false
  /// This Mac seals what it has after encryption was turned on: its key is the account's, and `migrated` isn't sent
  /// yet (the row's "Encrypting…").
  public private(set) var encrypting = false
  /// Asking the account's other Macs for its key, and answering their requests.
  public let keyRequests: LiveKeyRequests

  public init(backend: DewBackend, sources: LiveSyncSources, session: SessionStore?, history: HistoryStore?) {
    account = backend.account
    api = backend.api
    config = backend.config
    sync = backend.sync
    var sources = sources
    sources.deviceID = backend.config.deviceID
    sources.deviceName = backend.config.deviceName
    self.sources = sources
    self.session = session
    self.history = history
    keyRequests = LiveKeyRequests(device: backend.config.deviceID)
    keyRequests.now = { [weak self] in self?.now() ?? Date() }
    // The library reads the kept-unsynced workspaces from the state, so there's one list of them.
    sources.library.liveSyncDetachedWorkspaces = { [weak self] in self?.ledger?.state.detached ?? [] }
  }

  // MARK: On and off

  /// The account live sync last ran for on this data (its saved state's, `liveMeta`), as `SyncService.accountUUID`.
  func savedAccountID() -> String? {
    guard let database = session?.database else { return nil }
    return try? database.writer.read { db in
      try String.fetchOne(db, sql: "SELECT value FROM liveMeta WHERE key = ?", arguments: [LiveMetaRecord.account])
    }
  }

  /// Turns live sync on or off to match the account and auto-sync (call on sign-in, sign-out, and auto-sync changes). It
  /// runs only while the signed-in account owns the open data (`DewAccount.ownsOpenData`): never another account's.
  public func refresh() {
    let id = sync?.currentAccountID
    let wanted = !isStopped && account.ownsOpenData && sync?.autoSync.contains(.session) == true && id != nil
    if wanted, let id {
      if isActive, accountID == id {
        if sync?.autoSync.contains(.cookies) == true {
          if cookieTask == nil, initialSyncDone { startCookieChecks() }
        } else {
          cookieTask?.cancel()
          cookieTask = nil
        }
        return
      }
      if isActive { deactivate() }
      activate(id)
    } else if isActive {
      deactivate()
    }
  }

  func cookiePreferenceChanged() {
    cookiePreferenceVersion += 1
    if isActive { noteMacSync() }
    // When enabled again, apply any cookie rows cached while it was off and send any deferred changes.
    if syncsCookies, isActive { schedulePush(urgent: true) }
  }

  private func activate(_ id: UUID) {
    accountID = id
    isActive = true
    lastError = nil
    keepPauseReason()
    do {
      historyKey = try keyStore?.load(account: id.uuidString)
    } catch {
      historyKey = nil
      FlightJournal.shared.note(.syncError, note: "keychain load")
    }
    accountKeyID = nil
    recoveryMade = nil
    serverSeals = false
    encryption = nil
    encryptionAsked = nil
    keyRequests.reset()
    // Its hour's answers and requests are counted in the profile's settings, across launches.
    keyRequests.defaults = sync?.defaults
    // Requests this Mac answered before it relaunched can't be finished here any more: they go.
    keyRequests.dropAnswersFromBefore()
    Task { [weak self] in
      guard let self else { return }
      var loaded = (state: LiveSyncState(), fresh: true)
      if let database = self.session?.database {
        loaded = (try? await LiveSyncLedger.load(accountID: id, from: database, learned: self.learnedRecords)) ?? loaded
      }
      guard self.isActive, self.accountID == id else { return }
      if loaded.fresh { try? await self.history?.markAllUnsynced() }
      guard self.isActive, self.accountID == id else { return }
      self.ledger = LiveSyncLedger(accountID: id, state: loaded.state, replaceAll: loaded.fresh, learned: self.learnedRecords)
      // Before anything is compared: what an older build kept of the server's row without applying it. Only from a state
      // that really loaded (a fresh one has no copy, and its join applies the server's rows anyway).
      if !loaded.fresh, let p = self.sources.preferences {
        LiveSyncRecords.takeButtonsAnOlderBuildKept(loaded.state, into: p)
        LiveSyncRecords.takeUsageStatsAnOlderBuildKept(loaded.state, into: p)
        LiveSyncRecords.takeNewPagePositionAnOlderBuildKept(loaded.state, into: p)
        LiveSyncRecords.takeFavoriteRowsAnOlderBuildKept(loaded.state, into: p)
        LiveSyncRecords.takeWorkspaceSwitchLandingAnOlderBuildKept(loaded.state, into: p)
      }
      self.mirrorKeys()
      self.session?.liveTap = self
      self.observeSettings()
      // Agents' threads checked and stamped with this Mac before anything is compared.
      self.settleAgentThreads()
      // What changed while live sync was off (after a join that stopped half-way: once it's done).
      if self.ledger?.state.joining != true { self.noteEverything() }
      self.startPolling()
      let marks = self.resetMarks, answers = self.serverAnswers
      // The server's sets first: a cookie read before them would look like this Mac's change, and win.
      await self.syncNow()
      guard self.isActive, self.accountID == id else { return }
      if self.serverAnswers > answers { self.dropStaleResetNote(from: loaded.state, marks: marks) }
      self.initialSyncDone = true
      self.startCookieChecks()
    }
  }

  private func deactivate() {
    initialSyncDone = false
    movesReady = false
    pushTask?.cancel()
    resetShelvesWait()
    pollTask?.cancel()
    cookieTask?.cancel()
    pushTask = nil
    pushDue = nil
    pollTask = nil
    pollRests = false
    pollSleeps = false
    cookieTask = nil
    clearedHere = [:]
    cookieRestores = []
    doorbell?.stop()
    doorbell = nil
    isDoorbellConnected = false
    // Not answered: the join asks again when live sync next runs for this data.
    joinAnswer = nil
    joinAsked = false
    askWhileEmpty = false
    if joinQuestion != nil {
      joinQuestion = nil
      asksJoin?(nil)
    }
    // This Mac's request for the key goes as it stops (sync turned off while it waited: setup's Skip for now, Settings):
    // the other Macs' cards and notifications go now, not at the end of its 15 minutes. Turned off by the person, the
    // account hears this Mac no longer syncs cookies (a new Mac doesn't follow it). Once, as it is: nothing retries it.
    let changes = [keyRequests.withdrawal(), stopsByChoice ? macSyncOff() : nil].compactMap { $0 }
    if !changes.isEmpty, let ledger, let token = account.token {
      let api = self.api, device = config.deviceID, epoch = ledger.state.epoch, cursor = ledger.state.cursor, format = wire
      withdrawal = Task {
        _ = try? await api.pushRecords(changes, deviceID: device, epoch: epoch, after: cursor, format: format, keyID: nil,
                                       sealing: true, restores: true, token: token)
      }
    }
    saveNow()
    if session?.liveTap === self { session?.liveTap = nil }
    ledger = nil
    isActive = false
    accountID = nil
    keyRequests.reset()
  }

  /// The last request taken back as live sync stopped (`deactivate`): the next sync waits for it, and tests await it.
  @ObservationIgnored var withdrawal: Task<Void, Never>?
  /// Called as a sync starts waiting for `withdrawal` to go up, before it pushes anything (for tests).
  @ObservationIgnored var waitingForWithdrawal: (() -> Void)?
  /// The person changes the sync switches (`SyncService.setAutoSync`'s `chosen`, setup's Skip for now): live sync stopping
  /// now is theirs.
  @ObservationIgnored var stopsByChoice = false

  /// Another account's data opens in this process (`SyncService.stop`): the sync running now is canceled with its
  /// requests, the doorbell, polling, pushes and cookie checks stop, the state is written to this data's database, and
  /// nothing of it runs again. The next account's data has its own live sync.
  public func stop() {
    isStopped = true
    syncTask?.cancel()
    stoppedTask = syncTask
    syncTask = nil
    runAgain = false
    if isActive { deactivate() }
    cookies = nil
    asksJoin = nil
    willRemoveTabs = nil
    willRemoveWorkspaces = nil
    isLoaded = nil
    didChangeWorkspaceProfiles = nil
    didApply = nil
    openAgentThread = nil
    deleteAgentThread = nil
    archiveAgentThread = nil
    onRemoteDewAgentQuestion = nil
    onRemoteOutsideReply = nil
    onRemoteAnswer = nil
  }

  /// After `stop()`: the sync it canceled has ended. An engine call it was waiting on doesn't end with the task, so
  /// the switch waits for this before the engine lets go of this account's profiles (and opens the next one's).
  public func finished() async {
    await stoppedTask?.value
    stoppedTask = nil
  }

  /// Writes the state now (the app quits: the session store's own last flush writes it too).
  public func saveNow() {
    guard ledger?.hasWrites == true else { return }
    session?.flushSynchronously()
  }

  // MARK: Local changes

  /// `LiveSyncTap`: the state a batch carried wasn't saved; it goes with the next one.
  public func liveWritesNotSaved(_ writes: LiveStateWrites) {
    ledger?.markUnsaved(writes)
  }

  /// `LiveSyncTap`: the items of a batch, compared with the server's rows; what's pending is pushed soon.
  public func liveWrites(for drained: ModelChangeLog.Drained) -> LiveStateWrites? {
    guard let ledger else { return nil }
    if drained.library {
      noteAll()
    } else {
      let records = LiveSyncNames.wire(withoutViewerRows(withAgentChildren(withChildren(LiveSyncRecords.records(for: drained, in: sources)))),
                                       format: wire)
      if !records.isEmpty { ledger.mutate { LiveSyncEngine.diff(records, state: &$0, now: nowMS, moves: movesReady) } }
      // The keyboard settings as a whole: a remap reverted here is a record that goes.
      if drained.settings.contains(LiveSyncRecords.commandsSetting) { noteCommands() }
      if drained.settings.contains(LiveSyncRecords.extensionsSetting) { noteExtensions() }
    }
    if ledger.state.hasPending { schedulePush(urgent: LiveSyncEngine.hasUrgent(ledger.state)) }
    return ledger.takeWrites()
  }

  /// Every record against the server's (live sync turned on, a join).
  private func noteEverything() {
    healExtensions()
    noteAll()
    sweepRetiredAgentThreads()
    if let ledger, ledger.state.hasPending { schedulePush(urgent: LiveSyncEngine.hasUrgent(ledger.state)) }
    writeState()
  }

  /// Every record against the server's: the library's whole (what the server has that this Mac doesn't goes), the
  /// extensions' as they're sent (`outgoingExtensions`: only an uninstall here deletes one).
  private func noteAll() {
    guard let ledger else { return }
    reopenLearnedSiteSearch()
    // Changes kept under the names before format 1 (made while paused on an older Dew, or before the server knew format
    // 1): under the names now, with their times, before anything is compared.
    if wire >= 1 {
      ledger.mutate { state -> Set<String> in
        let before = state.pending
        LiveSyncNames.movePending(&state, keys: movesReady)
        return before == state.pending ? [] : Set(before.keys).union(state.pending.keys)
      }
    }
    let all = LiveSyncNames.wire(everything(), format: wire), held = LiveSyncRecords.heldAgentRecords(sources).union(LiveSyncRecords.heldPageRecords(sources))
    let extensions = outgoingExtensions()
    ledger.mutate { state in
      LiveSyncEngine.diffAll(all, collections: structure, state: &state, now: nowMS, held: held, moves: movesReady)
        .union(LiveSyncEngine.diff(extensions, state: &state, now: nowMS))
    }
  }

  /// Every record (not the extensions'), with the stub of a workspace the server has that's incognito here now
  /// (`incognitoStub`).
  private func everything() -> [LiveRecordKey: LiveFields] {
    var out = keepingUnknown(LiveSyncRecords.all(sources))
    for key in out.keys where isViewerRow(key) { out[key] = nil }
    for (k, base) in ledger?.state.base ?? [:] where !base.isDeleted && k.hasPrefix(LiveSyncRecords.workspace + "/") {
      guard let key = LiveRecordKey(string: k), out[key] == nil, let stub = LiveSyncRecords.incognitoStub(key, in: library) else { continue }
      out[key] = stub
    }
    return out
  }

  private func hasLiveRow(_ key: LiveRecordKey) -> Bool { ledger?.state.base[key.string].map { !$0.isDeleted } ?? false }

  /// A workspace that went (deleted, or turned incognito) takes its pages', folders' and dividers' records with it: the
  /// change log names the workspace only. A page that moved to another workspace keeps its record (each is looked up).
  private func withChildren(_ records: [LiveRecordKey: LiveFields?]) -> [LiveRecordKey: LiveFields?] {
    guard let ledger else { return records }
    var out = records
    var gone = Set<String>()
    for (key, fields) in records where key.collection == LiveSyncRecords.workspace && fields == nil {
      gone.insert(key.id)
      // Incognito now: its stub, over the record the server has.
      if hasLiveRow(key), let stub = LiveSyncRecords.incognitoStub(key, in: library) { out[key] = .some(stub) }
    }
    guard !gone.isEmpty else { return out }
    func owned(by parents: Set<String>, field: String, in collections: Set<String>) -> Set<String> {
      var ids = Set<String>()
      for (k, base) in ledger.state.base where !base.isDeleted {
        guard let key = LiveRecordKey(string: k), collections.contains(key.collection), let parent = base.fields[field]?.string,
              parents.contains(parent) else { continue }
        ids.insert(key.id)
        if out[key] == nil { out[key] = .some(LiveSyncRecords.record(for: key, in: sources)) }
      }
      return ids
    }
    let folders = owned(by: gone, field: "workspace", in: [LiveSyncRecords.page, LiveSyncRecords.folder])
    _ = owned(by: folders, field: "folder", in: [LiveSyncRecords.divider])
    return out
  }

  // MARK: Agents' threads

  /// An agent thread taken back (deleted, its source private now: `retiredAgentThreads`) takes its events' records with
  /// it: the change log names the retirement only, and events aren't in `structure`. Their changes not sent yet go too,
  /// so nothing of it goes up after: its queued writes are canceled, and the uploaded thread and events tombstoned.
  /// A thread that only stopped syncing (its source workspace removed, which an undo brings back; another Mac's thread
  /// that went here) leaves its events where they are.
  private func withAgentChildren(_ records: [LiveRecordKey: LiveFields?]) -> [LiveRecordKey: LiveFields?] {
    guard let ledger else { return records }
    var gone = Set<UUID>()
    for (key, fields) in records {
      if key.collection == LiveSyncRecords.agentRetired, fields != nil, let id = UUID(uuidString: key.id) { gone.insert(id) }
    }
    guard !gone.isEmpty else { return records }
    var out = records
    for id in gone {
      let key = LiveRecordKey(LiveSyncRecords.agentThread, id.uuidString)
      if out[key] == nil { out[key] = .some(LiveSyncRecords.record(for: key, in: sources)) }
    }
    for key in agentEventKeys(of: gone, in: ledger.state) where out[key] == nil {
      out[key] = .some(LiveSyncRecords.record(for: key, in: sources))
    }
    return out
  }

  /// Another Mac's thread with no row on the server (an account reset, a tombstone): the row is that Mac's to make, so
  /// none is made from here; a change of a row it has still goes.
  private func isViewerRow(_ key: LiveRecordKey) -> Bool {
    key.collection == LiveSyncRecords.agentThread && !hasLiveRow(key)
      && UUID(uuidString: key.id).flatMap { library.agentThread($0) }?.isRemote == true
  }

  private func withoutViewerRows(_ records: [LiveRecordKey: LiveFields?]) -> [LiveRecordKey: LiveFields?] {
    records.filter { key, fields in fields == nil || !isViewerRow(key) }
  }

  /// Agents' threads' writes chosen for a push, checked again right before it's sent (a wait came between): a record
  /// of a thread taken back since, or of this Mac's thread that doesn't sync now, stays out
  /// (the retirement's tombstones replace it with the next change). Deletes always go.
  func agentWritesStillAllowed(_ changes: [LiveChange]) -> [LiveChange] {
    changes.filter { change in
      guard change.delete == nil, Self.isAgentWrite(change.collection) else { return true }
      return agentWriteAllowed(LiveRecordKey(change.collection, change.id),
                               thread: change.set?["thread"]?.first?.string.flatMap(UUID.init(uuidString:)))
    }
  }

  /// The pending writes `agentWritesStillAllowed` would keep out now: left out before a push's limits, so they can't
  /// fill it and leave the rest behind for good.
  func blockedAgentWrites(_ state: LiveSyncState) -> Set<String> {
    var blocked = Set<String>()
    let prefixes = [LiveSyncRecords.agentThread + "/", LiveSyncRecords.agentEvent + "/"]
    for (k, pending) in state.pending where pending.delete == nil && prefixes.contains(where: k.hasPrefix) {
      guard let key = LiveRecordKey(string: k),
            !agentWriteAllowed(key, thread: pending.fields["thread"]?.value.string.flatMap(UUID.init(uuidString:))) else { continue }
      blocked.insert(k)
    }
    return blocked
  }

  private static func isAgentWrite(_ collection: String) -> Bool {
    collection == LiveSyncRecords.agentThread || collection == LiveSyncRecords.agentEvent
  }

  /// A thread's or event's record (`named`: the thread an event's write names) may go up now.
  private func agentWriteAllowed(_ key: LiveRecordKey, thread named: UUID?) -> Bool {
    let thread: UUID? = key.collection == LiveSyncRecords.agentThread ? UUID(uuidString: key.id)
      : named
        ?? UUID(uuidString: key.id).flatMap { library.agentThreadEvent($0) }?.threadID
        ?? ledger?.state.base[key.string].flatMap { LiveSyncRecords.agentThreadID(of: key, fields: $0.fields) }
    guard let thread, library.retiredAgentThreads[thread] == nil, let kept = library.agentThread(thread) else { return false }
    // This Mac's: its source still eligible in full, not only not private (a source deleted during the wait).
    return kept.isRemote || library.agentThreadSyncs(kept)
  }

  /// The events of `threads` the server has, or that wait to go up.
  private func agentEventKeys(of threads: Set<UUID>, in state: LiveSyncState) -> [LiveRecordKey] {
    let prefix = LiveSyncRecords.agentEvent + "/"
    var keys: [LiveRecordKey] = []
    for (k, base) in state.base where k.hasPrefix(prefix) && !base.isDeleted {
      if let key = LiveRecordKey(string: k), let thread = LiveSyncRecords.agentThreadID(of: key, fields: base.fields), threads.contains(thread) {
        keys.append(key)
      }
    }
    // Made here and not sent yet, a create over a tombstone too.
    for (k, pending) in state.pending where k.hasPrefix(prefix) && state.base[k]?.isDeleted != false {
      if let key = LiveRecordKey(string: k), let thread = pending.fields["thread"]?.value.string.flatMap(UUID.init(uuidString:)),
         threads.contains(thread) {
        keys.append(key)
      }
    }
    return keys
  }

  /// Agents' threads checked and stamped with this Mac (`BrowserLibrary.settleAgentThreadSync`), then any record of a
  /// thread taken back (`retiredAgentThreads`) the server still has goes, a late write from a Mac that was offline
  /// included.
  private func settleAgentThreads() {
    library.settleAgentThreadSync(device: config.deviceID, deviceName: config.deviceName, now: now())
    // Another Mac's thread taken back here (its source turned private here) goes, with its tab.
    for thread in library.agentThreads where thread.isRemote && library.retiredAgentThreads[thread.id] != nil {
      if let deleteAgentThread { deleteAgentThread(thread.id) } else { library.removeAgentThread(thread.id, retire: false) }
    }
    session?.flush()
    sweepRetiredAgentThreads()
  }

  /// Retirements that came with a push's answer are taken now, before the next push is chosen:
  /// nothing queued of their threads goes up after them. Their threads go when the rows are applied.
  private func takeIncomingRetirements(_ keys: Set<String>) {
    guard let ledger else { return }
    var retired: [UUID: Date] = [:]
    var sourcePrivate = Set<UUID>()
    for k in keys where k.hasPrefix(LiveSyncRecords.agentRetired + "/") {
      guard let base = ledger.state.base[k], !base.isDeleted, let key = LiveRecordKey(string: k), let id = UUID(uuidString: key.id) else { continue }
      retired[id] = Date(timeIntervalSince1970: base.fields["at"]?.number ?? 0)
      if base.fields["private"]?.bool == true { sourcePrivate.insert(id) }
    }
    guard !retired.isEmpty else { return }
    library.takeRetiredAgentThreads(retired, sourcePrivate: sourcePrivate)
    sweepRetiredAgentThreads(push: false)
  }

  /// Records of retired threads the server has (the thread's, its events'), or that wait to go up: they go. `push`: a
  /// push is scheduled for them (not from inside one, which sends them next).
  private func sweepRetiredAgentThreads(push: Bool = true) {
    guard let ledger else { return }
    let retired = Set(library.retiredAgentThreads.keys)
    guard !retired.isEmpty else { return }
    var local: [LiveRecordKey: LiveFields?] = [:]
    for (k, base) in ledger.state.base where k.hasPrefix(LiveSyncRecords.agentThread + "/") && !base.isDeleted {
      if let key = LiveRecordKey(string: k), let id = UUID(uuidString: key.id), retired.contains(id) { local[key] = .some(nil) }
    }
    for k in ledger.state.pending.keys where k.hasPrefix(LiveSyncRecords.agentThread + "/") {
      if let key = LiveRecordKey(string: k), let id = UUID(uuidString: key.id), retired.contains(id) { local[key] = .some(nil) }
    }
    for key in agentEventKeys(of: retired, in: ledger.state) { local[key] = .some(nil) }
    guard !local.isEmpty else { return }
    let now = nowMS
    let changed = ledger.mutate { state -> (keys: Set<String>, result: Bool) in
      let keys = LiveSyncEngine.diff(local, state: &state, now: now)
      return (keys, !keys.isEmpty)
    }
    if changed, push { schedulePush(urgent: true) }
  }

  /// Replies and answers typed on another Mac for this Mac's threads: each is claimed here and the claim
  /// written before anything is done with it (a claim that isn't saved lets it go, for the next sync),
  /// then checked (this account's sync, this Mac's thread, still syncing, not archived) and delivered once: an
  /// outside agent's reply on the thread's one path (`onRemoteOutsideReply`), a Dew Agent thread's as a new question through Dew Agent's guards, an
  /// answer to the question it names if that's still open. One claimed before and still `sending` was cut off half-way:
  /// `inDoubt`, never sent again.
  func deliverRemoteAgentEvents() async {
    guard isActive, let ledger else { return }
    let device = config.deviceID
    let here = config.deviceName
    // A run's own until it settles them.
    withRunHere = withRunHere.filter { id in
      let delivery = library.agentThreadEvent(id)?.delivery
      return delivery == .sending || delivery == .queued
    }
    for event in library.remoteAgentEventsToDeliver(device: device) {
      guard isActive, self.ledger === ledger, account.ownsOpenData else { return }
      guard let claimed = library.agentThreadEvent(event.id), claimed.delivery == .sending,
            library.agentThread(claimed.threadID)?.isRemote == false else { continue }
      if claimed.dispatchedAt != nil {
        // A run here has it and hasn't said yet: its run settles it.
        if withRunHere.contains(claimed.id) { continue }
        settleDelivery(claimed.id, .inDoubt, note: nil)
        continue
      }
      library.updateAgentThreadEvent(claimed.id) { $0.dispatchedAt = now() }
      // Checked at the send, after the claim's write: the account, this Mac's owning its data. Let go unsent when they
      // fail (nothing went: the next sync tries again, not `inDoubt`).
      guard session?.flushSynchronously() ?? true, isActive, self.ledger === ledger, account.ownsOpenData else {
        library.updateAgentThreadEvent(claimed.id) { $0.dispatchedAt = nil }
        return
      }
      // Then the thread's privacy and its lifecycle; the request an answer names is checked by the hook that gives it.
      guard let current = library.agentThreadEvent(claimed.id), current.delivery == .sending,
            let thread = library.agentThread(current.threadID), !thread.isRemote else { continue }
      guard library.agentThreadSyncs(thread) else { settleDelivery(current.id, .refused, note: "This chat stays on \(here)"); continue }
      guard thread.archivedAt == nil else { settleDelivery(current.id, .refused, note: "Archived on \(here) before it arrived"); continue }
      var result = AgentDeliveryResult(.refused, note: "\(thread.agentName) on \(here) can't take it")
      switch (thread.kind, current.kind) {
      case (.outside, .reply):
        // One path, as a reply typed here: checked again right before it goes, after any wait.
        let id = current.id
        let still: @MainActor () -> Bool = { [weak self] in self?.mayStillDeliver(id, ledger: ledger) ?? false }
        if let deliver = onRemoteOutsideReply {
          result = await deliver(thread, current, still)
          // Sent or kept for after its turn: the run settles it, through `sending` again.
          if result.delivery == .sending || result.delivery == .queued { withRunHere.insert(id) }
        } else {
          library.deliverRemoteReply(current)
          result = AgentDeliveryResult(library.agentThreadEvent(current.id)?.delivery ?? .pull, note: nil)
        }
      case (.dewAgent, .reply):
        // Dew Agent waits (its models, the person's sign-in): all of it checked again right before it's asked.
        let id = current.id
        let still: @MainActor () -> Bool = { [weak self] in self?.mayStillDeliver(id, ledger: ledger) ?? false }
        if let ask = onRemoteDewAgentQuestion { result = await ask(thread, current, still) }
      case (_, .answer):
        if let answer = onRemoteAnswer { result = answer(thread, current) }
      default:
        break
      }
      guard library.agentThreadEvent(current.id) != nil else { continue }
      settleDelivery(current.id, result.delivery, note: result.note)
    }
    writeState()
  }

  /// The claimed reply may still go to its thread here: this account's sync, the claim kept, this Mac's thread still
  /// syncing (its source not private, not taken back) and not archived.
  func mayStillDeliver(_ id: UUID, ledger: LiveSyncLedger) -> Bool {
    guard isActive, self.ledger === ledger, account.ownsOpenData, let event = library.agentThreadEvent(id), event.delivery == .sending,
          event.dispatchedAt != nil, let thread = library.agentThread(event.threadID), !thread.isRemote, thread.archivedAt == nil else { return false }
    return !library.agentSourceIsPrivate(thread) && library.agentThreadSyncs(thread)
  }

  private func settleDelivery(_ id: UUID, _ delivery: AgentThreadEvent.Delivery, note: String?) {
    library.updateAgentThreadEvent(id) {
      $0.delivery = delivery
      $0.deliveryNote = note
    }
  }

  /// The state's changes go to the database now (with the model's, if any).
  private func writeState() {
    if ledger?.hasWrites == true { session?.flush() }
  }

  /// History was cleared here (`since`: the start of what was cleared; nil: all of it): the other Macs clear it too.
  public func historyCleared(since: Date?) {
    guard isActive, let ledger else { return }
    let key = LiveRecordKey(LiveSyncRecords.historyClear, UUID().uuidString)
    let fields: LiveFields = ["from": .number(since.map(\.timeIntervalSince1970) ?? 0), "until": .number(now().timeIntervalSince1970)]
    ledger.mutate { LiveSyncEngine.diff([key: fields], state: &$0, now: nowMS) }
    writeState()
    schedulePush(urgent: true)
  }

  /// A visit was recorded: it goes up with the next push.
  public func visitRecorded() {
    guard isActive else { return }
    visitsPending = true
    schedulePush(urgent: false)
  }

  private func schedulePush(urgent: Bool) {
    // Changes wait to go up: polled for until they have (`pollNeeded`), as when the push can't go.
    repickPoll()
    let due = ContinuousClock.now + (urgent ? urgentDelay : ambientDelay)
    if let pushDue, pushDue <= due, pushTask != nil { return }
    pushTask?.cancel()
    pushDue = due
    pushTask = Task { [weak self] in
      do { try await Task.sleep(until: due) } catch { return }
      guard let self else { return }
      self.pushTask = nil
      self.pushDue = nil
      await self.syncNow()
    }
  }

  private var nowMS: Double { (now().timeIntervalSince1970 * 1000).rounded() }

  // MARK: Settings kept outside the library

  /// Preferences, Dew Agent settings and tips are watched (they're observable): a change is recorded like a library setting's.
  private func observeSettings() {
    if let p = sources.preferences { observe({ _ = LiveSyncRecords.preferencesRecord(p) }, as: LiveSyncRecords.preferencesSetting) }
    if let a = sources.dewAgent { observe({ _ = LiveSyncRecords.dewAgentRecord(a) }, as: LiveSyncRecords.dewAgentSetting) }
    // Weakly: the store is the open data's, let go with it on an account switch.
    if let s = sources.shortcuts { observe({ [weak s] in _ = s?.settings.settings }, as: LiveSyncRecords.commandsSetting) }
    if let t = sources.tips { observe({ [weak t] in _ = t.map(LiveSyncRecords.tipsRecord) }, as: LiveSyncRecords.tipsSetting) }
    observeExtensions()
  }

  /// The extensions' settings (the account's set, places, defaults) and Chrome's list being in: a change is recorded like
  /// a library setting's (`noteExtensions`).
  private func observeExtensions() {
    guard let m = sources.extensions else { return }
    observe({ [weak m] in _ = (m?.settings, m?.isInstalledListCurrent) }, as: LiveSyncRecords.extensionsSetting)
  }

  /// The app's extensions, once it has them (they're made after live sync): their records sync from now on.
  public func attachExtensions(_ model: ExtensionsModel) {
    guard sources.extensions !== model else { return }
    sources.extensions = model
    guard isActive, let ledger else { return }
    if ledger.state.joining, !ledger.state.webextJoined, !ledger.state.webextUnion {
      ledger.mutate { state -> Set<String> in
        state.webextUnion = true
        return []
      }
    }
    observeExtensions()
    library.changeLog.touchSetting(LiveSyncRecords.extensionsSetting)
  }

  /// The extensions' records against the server's (an uninstall here is a record that goes). Rows that waited for
  /// Chrome's list (`LiveSyncApplier.applyExtensions`) are applied once it's in.
  private func noteExtensions() {
    guard let ledger, let model = sources.extensions else { return }
    healExtensions()
    let records = outgoingExtensions()
    ledger.mutate { LiveSyncEngine.diff(records, state: &$0, now: nowMS) }
    // Uninstalls the server has (its row deleted, or it never had one, nothing pending): forgotten.
    let confirmed = Set(model.settings.removedHere.filter { id in
      let k = LiveRecordKey(LiveSyncRecords.webext, id).string
      return ledger.state.pending[k] == nil && (ledger.state.base[k]?.isDeleted ?? true)
    })
    if !confirmed.isEmpty { model.forgetRemovals(confirmed) }
    if ledger.state.hasPending { schedulePush(urgent: LiveSyncEngine.hasUrgent(ledger.state)) }
    let waiting = ledger.state.unapplied.contains { k in LiveRecordKey(string: k).map { LiveSyncRecords.extensionCollections.contains($0.collection) } ?? false }
    if waiting, model.isInstalledListCurrent, !running, !ledger.state.joining {
      Task { [weak self] in await self?.applyUnapplied(); self?.noteExtensionsJoined() }
    }
  }

  /// Rows of the account this Mac's extensions don't hold (`extensions.json` lost or unreadable: it started without them)
  /// are taken in again rather than sent over: an extension's row missing from the account here (not uninstalled here,
  /// nor another Mac's uninstall waiting) and, after a launch without the file, the defaults. They wait (unapplied) and
  /// apply once Chrome's list is in.
  private func healExtensions() {
    guard let ledger, let model = sources.extensions, !ledger.state.joining else { return }
    let removed = Set(model.settings.removedHere).union(model.settings.pendingUninstalls)
    var heal: [String] = []
    for (k, base) in ledger.state.base where !base.isDeleted && !ledger.state.unapplied.contains(k) {
      guard let key = LiveRecordKey(string: k) else { continue }
      if key.collection == LiveSyncRecords.webext {
        guard model.settings.account[key.id] == nil, !removed.contains(key.id), ExtensionsModel.syncs(id: key.id),
              model.info(key.id)?.isUnpacked != true, ledger.state.pending[k] == nil else { continue }
        heal.append(k)
      } else if key == LiveSyncRecords.extDefaultsKey, model.startedWithoutSettings {
        heal.append(k)
      }
    }
    if model.startedWithoutSettings { model.tookAccountDefaults() }
    guard !heal.isEmpty else { return }
    ledger.mutate { state -> Set<String> in
      for k in heal {
        state.unapplied.insert(k)
        state.shown[k] = nil
        state.pending[k] = nil
      }
      return Set(heal)
    }
  }

  /// This Mac's extensions met the account's (`LiveSyncState.webextJoined`), once: after the first apply of the account's
  /// rows, once Chrome's list is in and the account's defaults are applied, whether or not that sync ended in an error.
  /// So the first meeting always ends, and this Mac's own never keep winning over a later uninstall elsewhere.
  private func noteExtensionsJoined() {
    guard let ledger, let model = sources.extensions, !ledger.state.webextJoined, !ledger.state.joining, model.isInstalledListCurrent,
          ledger.state.cursor > 0 else { return }
    // The account's defaults applied (an extension's row that failed for good, a newer build's, doesn't hold it back).
    guard !ledger.state.unapplied.contains(LiveSyncRecords.extDefaultsKey.string) else { return }
    ledger.mutate { state -> Set<String> in
      state.webextJoined = true
      state.webextUnion = false
      return []
    }
    writeState()
    onExtensionsJoined?()
  }

  /// The keyboard settings against the server's (a remap reverted here is a record that goes).
  private func noteCommands() {
    guard let ledger, syncsCommands else { return }
    reopenLearnedSiteSearch()
    let commands = keepingUnknown(LiveSyncNames.wire(LiveSyncRecords.commandRecords(sources), format: wire))
    ledger.mutate { LiveSyncEngine.diffAll(commands, collections: LiveSyncRecords.commandCollections, state: &$0, now: nowMS, moves: movesReady) }
    if ledger.state.hasPending { schedulePush(urgent: LiveSyncEngine.hasUrgent(ledger.state)) }
  }

  /// Site Search rows (keywords, built-ins turned off) an earlier build took in on a sealed account
  /// (`v31-site-search-sync`) are under their server ids, sealed: it didn't know to open them. Opened and kept under their
  /// keywords, so they apply as the account's instead of waiting for good beside this Mac's own (a tombstone, with no
  /// field to open, by this Mac's keywords' ids and the built-ins'; one of a keyword this Mac doesn't have goes). Without
  /// the key they wait for it.
  private func reopenLearnedSiteSearch() {
    guard let ledger, let historyKey else { return }
    let learned = ledger.state.unapplied.filter(Self.isLearnedSiteSearch)
    guard !learned.isEmpty else { return }
    for keyword in (sources.shortcuts?.settings.settings.siteSearchShortcuts ?? [:]).keys {
      plainIDs[historyKey.opaqueID(LiveSyncRecords.siteSearch, keyword)] = keyword
    }
    for site in SiteSearch.builtIn { plainIDs[historyKey.opaqueID(LiveSyncRecords.siteSearchOff, site.keyword)] = site.keyword }
    var moves: [(from: String, to: LiveRow?)] = []
    for k in learned.sorted() {
      guard let key = LiveRecordKey(string: k), let base = ledger.state.base[k] else { continue }
      let row = LiveRow(collection: key.collection, id: key.id, seq: 0, device: base.device, deleted: base.isDeleted, fields: base.fields,
                        times: base.times, deletedAt: base.deletedAt)
      guard let opened = openIn(row), opened.id != row.id else {
        if base.isDeleted { moves.append((k, nil)) }
        continue
      }
      moves.append((k, opened))
    }
    guard !moves.isEmpty else { return }
    ledger.mutate { state -> Set<String> in
      var changed = Set<String>()
      for (from, row) in moves {
        state.base[from] = nil
        state.unapplied.remove(from)
        state.shown[from] = nil
        changed.insert(from)
        // A row this build took in since is newer.
        guard let row, state.base[row.key.string] == nil else { continue }
        let k = row.key.string
        state.base[k] = .init(fields: row.fields, times: row.times, deletedAt: row.deleted ? (row.deletedAt ?? 0) : nil, device: row.device)
        state.unapplied.insert(k)
        state.shown[k] = nil
        changed.insert(k)
      }
      return changed
    }
  }

  /// A Site Search row an earlier build took in under its server id (`reopenLearnedSiteSearch`).
  private static func isLearnedSiteSearch(_ key: String) -> Bool {
    LiveSyncRecords.siteSearchCollections.contains { key.hasPrefix($0 + "/s/") }
  }

  /// This Mac's Site Search keywords and built-ins turned off met the account's (`LiveSyncState.siteSearchJoined`), once:
  /// with the first apply after this Mac took the account's rows in (`applyUnapplied`), whether or not that sync ended in
  /// an error, so the first meeting always ends and this Mac's own never keep winning after it. Rows an earlier build
  /// took in hold it only while this Mac has no key to open them; with the key, one that still won't open is applied as
  /// the account's if it ever opens.
  private func noteSiteSearchJoined() {
    guard let ledger, sources.shortcuts != nil, !ledger.state.siteSearchJoined, ledger.state.cursor > 0,
          historyKey != nil || !ledger.state.unapplied.contains(where: Self.isLearnedSiteSearch) else { return }
    ledger.mutate { state -> Set<String> in
      state.siteSearchJoined = true
      return []
    }
    writeState()
  }

  /// The command settings' record with what the server's row holds that this build doesn't write
  /// (`LiveSyncRecords.keepingUnknown`).
  private func keepingUnknown(_ records: [LiveRecordKey: LiveFields]) -> [LiveRecordKey: LiveFields] {
    var out = records
    let key = LiveSyncRecords.commandSettingsKey
    guard let fields = records[key], let base = ledger?.state.base[key.string], !base.isDeleted else { return out }
    out[key] = LiveSyncRecords.keepingUnknown(fields, base: base.fields)
    return out
  }

  /// The extensions' records as this Mac sends them, built from what it has: each of its own against what it showed of
  /// the account's row (`LiveSyncRecords.outgoingWebext`, judged against what the diff compares with:
  /// `LiveSyncEngine.comparedFields`), and a delete only for one uninstalled here. One the account has that this Mac
  /// doesn't hold (a lost file, unpacked here, another Mac's uninstall waiting) isn't compared at all.
  private func outgoingExtensions() -> [LiveRecordKey: LiveFields?] {
    guard let ledger, let model = sources.extensions else { return [:] }
    var out: [LiveRecordKey: LiveFields?] = [:]
    for (key, fields) in LiveSyncRecords.extensionRecords(sources) {
      out[key] = outgoingExtension(key, fields, against: LiveSyncEngine.comparedFields(key.string, ledger.state))
    }
    for id in model.settings.removedHere where out[LiveRecordKey(LiveSyncRecords.webext, id)] == nil {
      out[LiveRecordKey(LiveSyncRecords.webext, id)] = .some(nil)
    }
    // Made here and gone again before the server heard of it.
    for k in ledger.state.pending.keys where ledger.state.base[k] == nil {
      guard let key = LiveRecordKey(string: k), LiveSyncRecords.extensionCollections.contains(key.collection), out[key] == nil else { continue }
      out[key] = .some(nil)
    }
    return out
  }

  /// A record as it's sent: a `webext` one against `shown` (`LiveSyncRecords.outgoingWebext`), any other as it is.
  private func outgoingExtension(_ key: LiveRecordKey, _ fields: LiveFields, against shown: LiveFields?) -> LiveFields {
    guard key.collection == LiveSyncRecords.webext else { return fields }
    return LiveSyncRecords.outgoingWebext(fields, shown: shown) { [library] in LiveSyncRecords.keepsExtensions(ofWorkspace: $0, in: library) }
  }

  /// The collections a whole library's records cover here.
  private var structure: Set<String> { LiveSyncRecords.structure(withCommands: syncsCommands) }

  /// The keyboard settings are compared with the server's: they're here, and no longer what the profile started with
  /// (untouched, they wait for the account's, and the server's rows are never taken for ones deleted here).
  private var syncsCommands: Bool { sources.shortcuts?.settings.settings.untouched == false }

  private var syncsCookies: Bool { sync?.autoSync.contains(.cookies) == true }

  private var hasSendableChanges: Bool {
    guard let ledger else { return false }
    let state = ledger.state
    // With Cookies off, a cookie set goes up only as the migration's reseal (the server's own set, sealed).
    return syncsCookies ? state.hasPending
      : state.pending.keys.contains { !$0.hasPrefix(LiveSyncRecords.cookies + "/") || LiveSyncEngine.resealsOnly($0, state) }
  }

  private func observe(_ read: @escaping @MainActor () -> Void, as setting: String) {
    guard isActive else { return }
    withObservationTracking(read) { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.isActive else { return }
        self.library.changeLog.touchSetting(setting)
        self.observe(read, as: setting)
      }
    }
  }

  // MARK: Sync

  /// Pushes what's pending (joining first when this Mac hasn't yet), then takes in what the other Macs changed.
  public func syncNow() async {
    guard isActive, !isStopped, !updateRequired, ledger != nil else { return }
    if running { runAgain = true; return }
    running = true
    defer { running = false }
    repeat {
      runAgain = false
      let task = Task { await self.runOnce() }
      syncTask = task
      await task.value
      syncTask = nil
    } while runAgain && isActive
    // What went up or failed picks the poll's wait again.
    repickPoll()
  }

  private func runOnce() async {
    // The request taken back as live sync last stopped goes up first (sync off and on again at once, setup's Skip for
    // now then Settings): a new request landing before that delete would be taken back by it, as the server takes a
    // request's delete whenever it comes.
    if let previous = withdrawal {
      waitingForWithdrawal?()
      await previous.value
    }
    guard account.ownsOpenData, let token = account.token, let accountID, let ledger else { return }
    let same = { [weak self] in
      self?.isActive == true && self?.accountID == accountID && self?.account.token == token && self?.ledger === ledger
        && self?.account.ownsOpenData == true
    }
    caughtUp = false
    settleAgentThreads()
    await takeICloudKeyIfThere()
    do {
      do {
        try await exchange(token: token, same: same)
      } catch is LiveEpochChanged {
        // "Reset account" on another Mac: join the new epoch (the workspaces kept unsynced here stay so). An answer
        // given for the old epoch's account doesn't hold for the new one's: asked again.
        joinAnswer = nil
        joinAsked = false
        var fresh = LiveSyncState()
        fresh.detached = ledger.state.detached
        // The keyboard met this account's before: the first sync's rule (the first Mac's keyboard whole) is behind it, so
        // after a reset its remaps merge like any other record.
        fresh.commandsJoined = ledger.state.commandsJoined
        fresh.webextJoined = ledger.state.webextJoined
        fresh.siteSearchJoined = ledger.state.siteSearchJoined
        fresh.wireFormat = ledger.state.wireFormat
        // Another Mac's reset: this Mac's session doesn't go up into the emptied account; it waits for that Mac's and
        // then asks. Its own reset: it goes up again at once.
        if !ledger.state.resetHere { fresh.afterReset = nowMS }
        // This Mac's Reset account of a sealed account: the new epoch gets a key.
        if ledger.state.resetHere { fresh.historyKeys.wantsKey = ledger.state.historyKeys.wantsKey }
        // The key across the reset (a plain Reset account keeps it). On the Mac that reset without
        // asking for a new one, it goes into the new epoch again with its recovery wrap (`sealHistoryIfDue`); on the
        // others it's kept until the new epoch's key record names the key (`noteKeys`, `mirrorKeys`). A new key: it goes.
        let old = ledger.state.historyKeys
        let kept = ledger.state.resetHere ? old.kept : historyKey?.id
        if let kept, historyKey?.id == kept {
          fresh.historyKeys.kept = kept
          if ledger.state.resetHere, old.recoveryKeyID == kept, let wrapped = old.recoveryWrapped {
            fresh.historyKeys.recoveryWrapped = wrapped
            fresh.historyKeys.recoveryKeyID = kept
            fresh.historyKeys.recoveryMade = old.recoveryMade
          }
        }
        ledger.replace(with: fresh)
        resetShelvesWait()
        if fresh.historyKeys.kept == nil {
          // The old epoch's key sealed records that are gone, and the account gets a new one (the resetting Mac makes
          // it; the others wait for its session, `afterReset`).
          keyStore?.delete(account: accountID.uuidString)
          historyKey = nil
        }
        keyRequests.reset()
        mirrorKeys()
        // This Mac's history goes up again into the new epoch (sealed, once it can: `holdsSealed`).
        try? await history?.markAllUnsynced()
        visitsPending = true
        guard same() else { return }
        try await exchange(token: token, same: same)
      }
      guard same() else { return }
      noteEncryption()
      // A join waiting for its answer, or for a reset account's session, hasn't synced (nothing went up).
      if !ledger.state.joining {
        lastSynced = now()
        lastError = nil
        sync?.noteSynced()
        // Caught up in the account's epoch with this Mac's key the server's: iCloud Keychain's copy may be put right.
        if caughtUp, sealsRecords, let key = historyKey, keyConfirmedThisLaunch != key.id {
          keyConfirmedThisLaunch = key.id
          copyKeyToICloudIfDue()
        }
        // The doorbell stopped sync while this round's last request was on its way: the reason stays.
        keepPauseReason()
        // Whether encryption is on or offered: once a launch after catching up, then once a day.
        if caughtUp, encryptionAsked.map({ now().timeIntervalSince($0) >= 86_400 }) ?? true {
          encryptionAsked = now()
          await refreshEncryption()
        }
      }
    } catch let error as DewAPIError where error.isUnauthorized {
      await account.checkIn()
    } catch let error as LiveUpdateRequired {
      guard same() else { return }
      // This Mac's push under the names before, refused: the account is on a newer format than it wrote. One it reads
      // is the server's own word that it knows that format: it writes it, and syncs again (`LiveSyncFormat.wire`).
      if wire < LiveSyncFormat.current {
        useFormat(LiveSyncFormat.current)
        runAgain = true
        return
      }
      stopForUpdate(error)
    } catch {
      guard same() else { return }
      if lastError == nil { FlightJournal.shared.note(.syncError, note: String(describing: type(of: error))) }
      lastError = SyncService.message(error)
      sync?.noteFailure(lastError)
      // Offline, join requests' cards still run out on time: their 15 minutes are by this
      // Mac's clock, and nothing else is read.
      keyRequests.tick(account: accountID.uuidString, key: sealsRecords ? historyKey : nil)
    }
    if same() { await applyUnapplied() }
    if same() {
      noteExtensionsJoined()
      sweepRetiredAgentThreads()
      await deliverRemoteAgentEvents()
    }
    if same(), caughtUp { await meetShelves(same: same) }
    if same() { noteShelvesMet() }
    writeState()
  }

  /// This Mac's Shelves meet the account's, once (`LiveSyncState.shelvesJoined`), after a sync that took in every row:
  /// the account's rows are applied (they waited, unapplied, so the account's half-arrived Shelves never show beside this
  /// Mac's), the rows of this Mac's the account has the like of give way (`BrowserLibrary.shelvesMeeting`; backed up
  /// first, as "Use your account's session" is), and the rest are compared with the server's, to go up with the next
  /// push. A new Mac (nothing of its own) only starts comparing.
  ///
  /// It waits while another Mac's first upload isn't finished (a meeting against part of it would keep twins of the
  /// rest): any bookmark row on the server last written by a device with no `shelvesmet` record. At most
  /// `resetWait` (10 minutes) after it first waited this launch, or until "Sync now" (`askWhileWaiting`): a Mac that quit
  /// half-way through its upload and never comes back doesn't keep this Mac's Shelves from syncing for good.
  private func meetShelves(same: () -> Bool) async {
    guard let ledger, !ledger.state.shelvesJoined, !ledger.state.joining, ledger.state.afterReset == nil else { return }
    // Not without the account's key: its sealed rows aren't here, so the account
    // would look empty, this Mac's own would meet nothing, and the account's would come in beside them once the key does
    // (a Mac that imported Chrome's bookmarks, then signed in to a sealed account, with two of each). They meet then.
    guard !needsHistoryKey else { return }
    let prefix = LiveSyncRecords.bookmark + "/"
    func own() -> Set<String> { Set(library.shelfItems.keys.filter { ledger.state.base[prefix + $0] == nil }) }
    // A Mac with no Shelves of its own has nothing to meet twice: it takes what's there now.
    let hasOwn = !own().isEmpty
    if hasOwn, let uploading = Self.shelvesUploading(ledger.state, device: config.deviceID), !meetShelvesNow {
      let since = shelvesWaitSince ?? nowMS
      let left = since + Self.resetWait * 1000 - nowMS
      if shelvesWaitSince == nil {
        shelvesWaitSince = since
        // A sync when the wait ends, however idle this Mac is then.
        shelvesWaitTask?.cancel()
        shelvesWaitTask = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(Int(max(0, left)) + 1000))
          guard !Task.isCancelled, let self else { return }
          self.shelvesWaitTask = nil
          await self.syncNow()
        }
      }
      guard left <= 0 else {
        Logger(subsystem: "com.dewbrowser.macos", category: "live-sync").notice("shelves wait for another Mac's upload (\(uploading.count, privacy: .public) devices)")
        return
      }
    }
    // Backed up before anything changes (applied first, a failed backup would leave the account's rows beside this
    // Mac's, unmet): when this Mac has rows of its own and the account has rows they may give way to.
    let accountHasRows = ledger.state.base.contains { $0.key.hasPrefix(prefix) && !$0.value.isDeleted }
    if hasOwn && accountHasRows {
      if let failed = shelvesBackupFailed, nowMS - failed < Self.backupRetry * 1000 { return }
      do {
        try await backUp()
        shelvesBackupFailed = nil
      } catch {
        // Nothing changed: tried again in an hour.
        shelvesBackupFailed = nowMS
        Logger(subsystem: "com.dewbrowser.macos", category: "live-sync").error("shelves: backup before meeting failed")
        return
      }
      guard same(), self.ledger === ledger, !ledger.state.shelvesJoined else { return }
    }
    // The account's rows, then what this Mac's give way to, in one main-actor turn.
    var summary = LiveSyncApplySummary()
    apply(LiveSyncEngine.unappliedPlan(ledger.state).only(LiveSyncRecords.bookmark), summary: &summary)
    let plan = library.shelvesMeeting(own: own())
    library.take(plan)
    if !plan.isEmpty {
      Logger(subsystem: "com.dewbrowser.macos", category: "live-sync")
        .notice("shelves met the account's: \(plan.dropped, privacy: .public) gave way, \(plan.moved, privacy: .public) moved or changed")
    }
    resetShelvesWait()
    let records = LiveSyncRecords.bookmarkRecords(library)
    ledger.mutate { state -> Set<String> in
      state.shelvesJoined = true
      return LiveSyncEngine.diffAll(records, collections: [LiveSyncRecords.bookmark], state: &state, now: nowMS)
    }
    if ledger.state.hasPending { schedulePush(urgent: true) }
    if !summary.isEmpty { didApply?(summary) }
  }

  /// How long a failed backup before meeting waits before it's tried again (seconds).
  nonisolated static let backupRetry: TimeInterval = 3600

  /// The meeting's wait starts over: live sync stopped (on again later, it waits its full time for an upload still cut
  /// off), another account's or epoch's state, or the meeting done. "Sync now" pressed during it doesn't carry over.
  private func resetShelvesWait() {
    shelvesWaitSince = nil
    meetShelvesNow = false
    shelvesWaitTask?.cancel()
    shelvesWaitTask = nil
  }

  /// The devices whose bookmark rows are on the server but whose Shelves aren't all up yet (no `shelvesmet` record),
  /// this Mac aside; nil for none.
  nonisolated static func shelvesUploading(_ state: LiveSyncState, device: String) -> Set<String>? {
    let prefix = LiveSyncRecords.bookmark + "/"
    var writers = Set<String>()
    for (k, base) in state.base where !base.isDeleted && k.hasPrefix(prefix) { writers.insert(canonicalID(base.device)) }
    writers.remove(canonicalID(device))
    let waiting = writers.filter { state.base[LiveRecordKey(LiveSyncRecords.shelvesMet, $0).string].map(\.isDeleted) ?? true }
    return waiting.isEmpty ? nil : waiting
  }

  /// Once this Mac's Shelves met the account's and none of its bookmark changes are pending: its `shelvesmet` record,
  /// unless the server has it (written again after "Reset account").
  private func noteShelvesMet() {
    guard let ledger, ledger.state.shelvesJoined else { return }
    let key = LiveRecordKey(LiveSyncRecords.shelvesMet, Self.canonicalID(config.deviceID))
    guard ledger.state.base[key.string].map(\.isDeleted) ?? true, ledger.state.pending[key.string] == nil,
          !ledger.state.pending.keys.contains(where: { $0.hasPrefix(LiveSyncRecords.bookmark + "/") }) else { return }
    ledger.mutate { LiveSyncEngine.diff([key: ["at": .number(nowMS / 1000)]], state: &$0, now: nowMS) }
    schedulePush(urgent: true)
  }

  // MARK: Each Mac's switches

  /// How long a Mac's `macsync` record counts for a new Mac after it was last written (ms): a Mac that stopped syncing
  /// (signed out, wiped, given away) stops counting. And how often a Mac writes it again while nothing changed.
  nonisolated static let macCountsFor: Double = 30 * 24 * 3600 * 1000
  nonisolated static let macSeenEvery: Double = 24 * 3600 * 1000

  private var macSyncKey: LiveRecordKey { LiveRecordKey(LiveSyncRecords.macSync, Self.canonicalID(config.deviceID)) }

  /// This Mac's record (`LiveSyncRecords.macSync`): whether it syncs cookies, written when that differs from the
  /// account's copy or the copy is a day old. At every sync's push (so a build that has it writes it once, with Cookies
  /// off too) and when Cookies is turned on or off.
  private func noteMacSync() {
    guard let ledger, !ledger.state.joining else { return }
    let key = macSyncKey
    let cookies = syncsCookies
    let base = ledger.state.base[key.string]
    if let base, !base.isDeleted, base.fields["cookies"]?.bool == cookies, nowMS - base.newest < Self.macSeenEvery { return }
    if let pending = ledger.state.pending[key.string], pending.fields["cookies"]?.value.bool == cookies { return }
    ledger.mutate { LiveSyncEngine.diff([key: ["cookies": .bool(cookies), "seen": .number((nowMS / 1000).rounded())]], state: &$0, now: nowMS) }
    schedulePush(urgent: true)
  }

  /// This Mac stops syncing cookies as live sync stops: its record, if the account's copy says it syncs them.
  private func macSyncOff() -> LiveChange? {
    guard let base = ledger?.state.base[macSyncKey.string], !base.isDeleted, base.fields["cookies"]?.bool == true else { return nil }
    let at = nowMS
    return LiveChange(collection: LiveSyncRecords.macSync, id: macSyncKey.id,
                      set: ["cookies": [.bool(false), .number(at)], "seen": [.number((at / 1000).rounded()), .number(at)]])
  }

  /// Whether another of the account's Macs syncs cookies: its `macsync` record says so and was written in the last
  /// 30 days (`macCountsFor`).
  nonisolated static func othersSyncCookies(_ state: LiveSyncState, device: String, now: Double) -> Bool {
    let prefix = LiveSyncRecords.macSync + "/"
    let own = prefix + canonicalID(device)
    return state.base.contains { key, base in
      key.hasPrefix(prefix) && key != own && !base.isDeleted && base.fields["cookies"]?.bool == true && now - base.newest < macCountsFor
    }
  }

  /// A new Mac's Cookies switch at its first join (or first sync, on a Mac that joined the account before), the
  /// account's rows all in (`SyncService.carryCookiesOnJoin`): on if
  /// another of the account's Macs syncs cookies, else left off. Once; its sign-ins come once the key does (a sealed
  /// account's). Not followed after: each Mac keeps its own switch.
  private func carryCookiesIfDue() {
    guard let sync, let ledger, let id = accountID?.uuidString,
          sync.defaults.string(forKey: SyncService.Keys.cookiesFromOtherMacs) == id else { return }
    sync.defaults.removeObject(forKey: SyncService.Keys.cookiesFromOtherMacs)
    guard !sync.autoSync.contains(.cookies), Self.othersSyncCookies(ledger.state, device: config.deviceID, now: nowMS) else { return }
    sync.setAutoSync(sync.autoSync.union(.cookies), showNotification: false)
  }

  private func exchange(token: String, same: () -> Bool) async throws {
    guard let ledger else { return }
    // The key came while a join waited for it (`repullDue`): the join starts over, so every record comes in readable and
    // the question counts the account's session. At the start of an exchange: clearing the epoch in the middle of one
    // would read as another Mac's Reset account there, which lets the key go. The new join's state starts without it.
    if ledger.state.joining, ledger.state.historyKeys.repullDue {
      ledger.mutate { state -> Set<String> in
        state.epoch = nil
        return []
      }
      writeState()
    }
    if ledger.state.epoch == nil {
      // The first sync for this account here (or after a reset): the server's records first, page by page.
      // A join started again for the key (`repullDue`) is still the same join: fresh if the first one was.
      let fresh = ledger.state.joining ? ledger.state.joinedFresh : ledger.state.base.isEmpty
      var state = LiveSyncState()
      let first = try await api.pullRecords(after: 0, limit: 1, sealing: true, token: token)
      state.epoch = first.epoch
      state.wireFormat = LiveSyncFormat.wire(after: first, had: ledger.state.wireFormat)
      noteSeal(first)
      serverAnswers += 1
      // A sealed account (its key there or not yet): nothing of the sealed collections goes up from here without it.
      state.historyKeys.serverSealed = first.sealed == true
      state.joining = true
      state.joinedFresh = fresh
      state.detached = ledger.state.detached
      state.afterReset = ledger.state.afterReset
      state.historyKeys.wantsKey = ledger.state.historyKeys.wantsKey
      // The key kept across a Reset account, with the recovery wrap the Mac that reset sends again (`sealHistoryIfDue`).
      state.historyKeys.kept = ledger.state.historyKeys.kept
      if let kept = state.historyKeys.kept, ledger.state.historyKeys.recoveryKeyID == kept {
        state.historyKeys.recoveryWrapped = ledger.state.historyKeys.recoveryWrapped
        state.historyKeys.recoveryKeyID = kept
        state.historyKeys.recoveryMade = ledger.state.historyKeys.recoveryMade
      }
      // Rejoining after a reset: the keyboard met this account's before (a new account's state starts without it).
      state.commandsJoined = ledger.state.commandsJoined
      state.webextJoined = ledger.state.webextJoined
      state.siteSearchJoined = ledger.state.siteSearchJoined
      // A first join for this account here: this Mac's extensions join the account's (`LiveExtensions.swift`). (A build
      // without them, or before they're attached: `attachExtensions` marks a join still under way.)
      state.webextUnion = !state.webextJoined && sources.extensions != nil
      guard same() else { return }
      ledger.replace(with: state)
      resetShelvesWait()
      writeState()
    }
    if ledger.state.joining {
      try await finishJoin(token: token, same: same)
      guard same() else { return }
      if ledger.state.joining {
        // The join just found the account sealed (its pull named the key): iCloud Keychain's copy first, read now rather
        // than at the next sync, so a Mac it reaches never asks the other Macs (a card and a notification there for
        // nothing). Taken, the join starts over with the key (`repullDue`).
        if needsHistoryKey { await takeICloudKeyIfThere() }
        guard same() else { return }
        // A sealed account's join waits for the key (`finishJoin`): meanwhile this Mac still asks the account's other
        // Macs for it, and hears their answers. Once the key is here (a code, iCloud Keychain's copy) while the join
        // waits on its question, the request's delete still goes up, so the other Macs' cards go.
        if needsHistoryKey || !keyRequests.outbox.isEmpty { try await askWhileJoining(token: token, same: same) }
        return
      }
    }
    // Whether this Mac syncs cookies, in this push (joined: a new Mac's first goes once its join is done).
    noteMacSync()
    // The account's key first, when this Mac is to make it: no visit goes up readable just before.
    _ = await sealHistoryIfDue()
    // This sync pushes whatever is pending now: a push scheduled for it isn't needed any more.
    pushTask?.cancel()
    pushTask = nil
    pushDue = nil
    var pushed = false
    var pushes = 0
    // A key record refused goes again at the next sync, not at every pass of this one.
    var refusedThisSync = Set<String>()
    for _ in 0..<40 {
      // At most 500 changes and about 3 MB a push (the server takes 4).
      let includeCookies = syncsCookies
      var budget = Self.pushBytes
      // The key records and join requests first, and counted: a push carries at most `pushChanges` changes in all (the
      // server refuses one with more whole, and nothing would ever go).
      let unsentKeys = keyChanges().filter { !refusedThisSync.contains($0.name) }
      let keys = Self.within(&budget, unsentKeys.map(\.change))
      // Join requests: this Mac's own, its answers, Allow and Don't allow (a hundred at most: they never fill a push).
      let requests = Self.within(&budget, Array(keyRequests.outbox.prefix(100)))
      // A sealed account's records go up only sealed: without the key here (or before it's made) they wait, and the
      // rest are picked from what can go (thousands held mustn't fill the push and keep the others back). Nothing of the
      // model's goes up until this Mac writes format 2 (`LiveSyncFormat.sendsFrom`): it has no names before for
      // format 2's (`LiveSyncNames`), so they wait for a server that knows it (the first pull says so), and stay in the
      // ledger meanwhile.
      let chosen = wire < LiveSyncFormat.sendsFrom ? [] : Self.within(&budget, LiveSyncEngine.changes(holdsSealed ? Self.withoutSealed(ledger.state) : ledger.state,
                                                               limit: Self.pushChanges - keys.count - requests.count, includeCookies: includeCookies,
                                                               skipping: blockedAgentWrites(ledger.state).union(heldMoves(ledger.state))))
      // Its deletes are on their way: one undone since goes up again as a record made after it (`LiveSyncEngine.diff`).
      // (The agent checks after the wait below keep every delete, so these are the deletes that go.)
      if chosen.contains(where: { $0.delete != nil || $0.set?["theme"] != nil }) {
        ledger.mutate { state -> Set<String> in LiveSyncEngine.markSent(chosen, state: &state) }
      }
      // What the changes were made from (a cookie check may note more while the visits are read).
      let sent = ledger.state.pending
      // A sealed account's visits go up only sealed: without the key here they wait (`needsHistoryKey`), as they do on
      // a Mac that seals while the account's key isn't made yet (another Mac's Reset account, whose Mac makes it).
      let fetched = holdsSealed ? [] : try await pendingVisits(limit: Self.pushChanges - chosen.count - keys.count - requests.count)
      guard same() else { return }
      // Agents' threads' privacy and retirements as they are now, after the wait: checked again, as a source may have
      // gone during it.
      let changes = agentWritesStillAllowed(chosen)
      // The setting can change while visits are read. Reselect with cookies off before starting a new request.
      if includeCookies, !syncsCookies {
        if !fetched.isEmpty { visitsPending = true }
        continue
      }
      let visits = Self.within(&budget, fetched.map(Self.change))
      if visits.count < fetched.count { visitsPending = true }
      guard !changes.isEmpty || !keys.isEmpty || !visits.isEmpty || !requests.isEmpty else { break }
      // Caught up again only once this push's answer, and any pull after it, reach the end (a later pull cut off must
      // not leave an earlier one's word standing).
      caughtUp = false
      let page = try await api.pushRecords(keys + requests + changes.map(sealOut) + visits.map(sealOut), deviceID: config.deviceID, epoch: ledger.state.epoch,
                                           after: ledger.state.cursor, format: wire, keyID: sealsRecords ? historyKey?.id : nil, sealing: true,
                                           restores: true, token: token)
      serverAnswers += 1
      guard same() else { return }
      noteSealed(page)
      noteFormat(page)
      noteCookiesCleared(page)
      if page.epoch != ledger.state.epoch { throw LiveEpochChanged() }
      if page.reset == true { try await redownload(token: token, same: same); return }
      noteSeal(page)
      let rejected = (page.rejected ?? []).map(plainRejected)
      // A readable visit refused because another Mac sealed the account meanwhile stays unsynced: it goes up again,
      // sealed, once this Mac has the key. Any other refusal (too large, say) is final, as
      // before: kept unsynced it would be sent again at every sync, and enough of them would stall history.
      let sealedMeanwhile = !sealsRecords && (accountKeyID != nil || ledger.state.historyKeys.serverSealed)
      let refusedVisits = sealedMeanwhile
        ? Set(rejected.filter { $0.collection == LiveSyncRecords.visit && $0.reason == "invalid" }.compactMap(\.id)) : []
      try await history?.markSynced(visits.map(\.id).filter { !refusedVisits.contains($0) })
      keyRequests.sent(requests, rejected: rejected)
      // A key record refused (a recovery wrap judged against a key that changed meanwhile) is sent again; a lost key
      // race clears them all (`lostKeyRace`).
      let refusedKeys = Set(rejected.filter { $0.collection == LiveSyncRecords.syncKey }.compactMap(\.id))
      let names = Set(unsentKeys.prefix(keys.count).map(\.name))
      let sentKeys = names.filter { !refusedKeys.contains($0 == "migrated" ? "account" : $0) }
      refusedThisSync.formUnion(names.subtracting(sentKeys))
      if !sentKeys.isEmpty { ledger.mutate { state -> Set<String> in state.historyKeys.unsent.subtract(sentKeys); return [] } }
      // Another Mac's key got in first: this Mac's goes, and the account's comes with a download of everything.
      if rejected.contains(where: { $0.collection == LiveSyncRecords.syncKey && $0.id == "account" && $0.reason == "stale" }) { lostKeyRace() }
      let refused = refuse(rejected.filter { $0.collection != SyncJoin.collection }, sent: sent)
      var answered = try await take(page.records, cursor: page.more ? nil : page.cursor)
      if page.more { answered.formUnion(try await pullPages(after: page.cursor, token: token, same: same).keys) }
      guard same() else { return }
      takeIncomingRetirements(answered)
      // Only once every page is in: a change's row may come on a later one.
      let unanswered = changes.map { LiveRecordKey($0.collection, $0.id) }.filter { !answered.contains($0.string) && !refused.contains($0.string) }
      ledger.mutate { state -> Set<String> in
        LiveSyncEngine.settle(unanswered, sent: sent, state: &state)
        return Set(unanswered.map(\.string))
      }
      pushed = true
      pushes += 1
    }
    // Years of history go up over several syncs, one after the other; so does a first upload of 20,000 bookmarks, or a
    // 20,000-page delete, without leaving what's behind it (the workspaces' changes) for the next poll.
    if visitsPending || (pushes == 40 && hasSendableChanges) { schedulePush(urgent: true) }
    if ledger.state.historyKeys.repullDue, !ledger.state.joining {
      try await redownload(token: token, same: same)
      guard same() else { return }
      // Done only now: a download that failed half-way is tried again at the next sync.
      ledger.mutate { state -> Set<String> in
        state.historyKeys.repullDue = false
        return []
      }
      // What this Mac has and the server doesn't (a field the scrub emptied, its own changes held without the key)
      // goes up, sealed.
      noteEverything()
    }
    if await sealHistoryIfDue() { schedulePush(urgent: true) }
    if !pushed {
      let pulled = try await pullPages(after: ledger.state.cursor, token: token, same: same)
      ringable(pulled.doorbell, token: token)
    }
    // Without the account's key, this Mac asks the account's other Macs for it by itself, at most once an hour (then Ask).
    // iCloud Keychain's copy first, as a join does: this sync may be the one that found the account sealed.
    if needsHistoryKey, !keyRequests.hasAsked, !ledger.state.joining { await takeICloudKeyIfThere() }
    if needsHistoryKey, !keyRequests.hasAsked, !ledger.state.joining { keyRequests.startAsking(byItself: true) }
    keyRequests.tick(account: accountID?.uuidString ?? "", key: sealsRecords ? historyKey : nil)
    // What it queued (an answer, a reveal, a delete) goes in another pass now: the other device is waiting on it.
    if !keyRequests.outbox.isEmpty { runAgain = true }
    caughtUp = same()
    // The account's rows are all here: a new Mac's Cookies switch follows the other Macs, once (on a Mac that synced
    // this account before, its join done then, at this sync rather than a join's).
    if caughtUp { carryCookiesIfDue() }
    // The server's rows are in: favorites and remaps under their keys from before move now, from them, and go up next.
    if caughtUp, !movesReady {
      movesReady = true
      noteAll()
      if ledger.state.hasPending { schedulePush(urgent: false) }
    }
  }

  /// The move's changes waiting to go up, held until this launch's first exchange is in (`movesReady`): changes under keys
  /// from before format 1 (made while paused on an older Dew), and every record waiting to be made under a key now that
  /// has a key before and no row yet (a move made on an earlier launch that couldn't send, a shortcut changed meanwhile),
  /// whether or not its row before is still live: a pull during the exchange can delete that row, and the make, let go
  /// then, would bring the item back. Once the server's rows are in they're compared again: a favorite removed elsewhere
  /// meanwhile has left this Mac, and its make goes. A favorite made new here just waits one exchange.
  private func heldMoves(_ state: LiveSyncState) -> Set<String> {
    guard !movesReady, state.wireFormat >= 1 else { return [] }
    return Set(state.pending.compactMap { k, pending -> String? in
      guard let key = LiveRecordKey(string: k) else { return nil }
      if LiveSyncNames.current(key) != key { return k }
      return pending.create && state.base[k] == nil && !LiveSyncNames.earlier(key, in: state).isEmpty ? k : nil
    })
  }

  /// While a join waits: this Mac's request for the key (made by itself, at most once an hour, only while the key is
  /// missing), its reveal and its delete go up alone, and the answers come back, as the push loop sends them once joined.
  /// Nothing else of this Mac's goes up.
  private func askWhileJoining(token: String, same: () -> Bool) async throws {
    guard let ledger else { return }
    if needsHistoryKey, !keyRequests.hasAsked { keyRequests.startAsking(byItself: true) }
    keyRequests.tick(account: accountID?.uuidString ?? "", key: nil)
    for _ in 0..<4 {
      let requests = Array(keyRequests.outbox.prefix(100))
      guard !requests.isEmpty else { break }
      let page = try await api.pushRecords(requests, deviceID: config.deviceID, epoch: ledger.state.epoch, after: ledger.state.cursor,
                                           format: wire, keyID: nil, sealing: true, restores: true, token: token)
      serverAnswers += 1
      guard same() else { return }
      if page.epoch != ledger.state.epoch { throw LiveEpochChanged() }
      noteSealed(page)
      noteFormat(page)
      noteCookiesCleared(page)
      noteSeal(page)
      keyRequests.sent(requests, rejected: (page.rejected ?? []).map(plainRejected))
      _ = try await take(page.records, cursor: page.more ? nil : page.cursor)
      if page.more { _ = try await pullPages(after: page.cursor, token: token, same: same) }
      guard same() else { return }
      keyRequests.tick(account: accountID?.uuidString ?? "", key: nil)
    }
  }

  // MARK: Turning encryption on

  /// Asks the server whether encryption is on, offered, and which of the account's Macs run an older Dew. A failure
  /// keeps what it said last.
  public func refreshEncryption() async {
    guard isActive, let token = account.token, let id = accountID else { return }
    guard let status = try? await api.encryptionStatus(token: token), isActive, accountID == id else { return }
    if encryption != status { encryption = status }
  }

  /// Turns encryption on for the account (Settings' Turn on, confirmed in its dialog): from the next sync this Mac
  /// makes the account's key and seals everything it has. One way. Throws the server's refusal.
  public func turnOnEncryption() async throws {
    guard isActive, let token = account.token, let id = accountID else { throw DewAPIError.notSignedIn }
    let status = try await api.turnOnEncryption(token: token)
    guard isActive, accountID == id else { return }
    encryption = status
    if status.on && !serverSeals { serverSeals = true }
    Task { [weak self] in await self?.syncNow() }
  }

  /// `encryptionOn` and `encrypting`, from what this Mac knows.
  private func noteEncryption() {
    let keys = ledger?.state.historyKeys
    let on = serverSeals || sealsHistory || accountKeyID != nil || keys?.serverSealed == true || encryption?.on == true
    if encryptionOn != on { encryptionOn = on }
    let sealing = hasHistoryKey && accountKeyID != nil && keys?.migrated == nil
    if encrypting != sealing { encrypting = sealing }
  }

  /// Whether the server's answer says the account is switched on for encrypted sync.
  private func noteSeal(_ page: DewAPIClient.LivePage) {
    let seals = page.seal == true
    if serverSeals != seals { serverSeals = seals }
  }

  nonisolated static let pushBytes = 3_000_000
  /// The most changes a push carries, every kind together (the server's `MAX_CHANGES`).
  nonisolated static let pushChanges = 500

  /// `state` with its sealed collections' pending changes left out (they wait for the account's key).
  nonisolated static func withoutSealed(_ state: LiveSyncState) -> LiveSyncState {
    var out = state
    out.pending = state.pending.filter { !isSealedCollection($0.key) }
    return out
  }

  /// The first of `changes` that fit in `budget` bytes (JSON), taken from it.
  static func within(_ budget: inout Int, _ changes: [LiveChange]) -> [LiveChange] {
    let encoder = JSONEncoder()
    var out: [LiveChange] = []
    for change in changes {
      let size = (try? encoder.encode(change).count) ?? .max
      guard size <= budget else { break }
      budget -= size
      out.append(change)
    }
    return out
  }

  /// Changes the server didn't take stop being sent: a cookie set older than the server's ("stale") gives way to the
  /// server's; a record too large or unreadable stays this Mac's own until it changes again. Returns their keys.
  ///
  /// The server's set isn't always in the same answer: it may have come earlier (in an earlier push's answer of this
  /// sync, while this Mac's cookies were being read), when this Mac's pending set was newer and kept it from being
  /// applied. So a stale set's record waits to be applied (`unapplied`, with what the engine shows now), and the
  /// server's set replaces this Mac's either way.
  ///
  /// A set the person cleared on purpose while it was on its way up unmarked (`sent`: the pending changes the push sent)
  /// stays: the refusal was of what was sent, and the marked clear goes in the next push.
  private func refuse(_ rejected: [DewAPIClient.LivePage.Rejected], sent: [String: LiveSyncState.Pending]) -> Set<String> {
    guard let ledger, !rejected.isEmpty else { return [] }
    let keys = Set(rejected.compactMap { r -> String? in
      guard let collection = r.collection, let id = r.id else { return nil }
      return LiveRecordKey(collection, Self.canonicalID(id)).string
    })
    let stale = Set(rejected.filter { $0.reason == "stale" }.compactMap { r -> String? in
      guard let collection = r.collection, let id = r.id else { return nil }
      return LiveRecordKey(collection, Self.canonicalID(id)).string
    })
    // A wipe the server refused (`live.ts` `cookieWipe`: `LiveCookies.wipeSites` or more empty sets this Mac didn't
    // mark as the person's): every cookie set it refused comes back as the server has it.
    let emptiedRefused = stale.filter { k in
      k.hasPrefix(LiveSyncRecords.cookies + "/") && sent[k].map { LiveSyncEngine.isEmptyCookieSet($0) && $0.cleared != true } == true
    }
    let wiped = emptiedRefused.count >= LiveCookies.wipeSites
    if wiped {
      cookieRestores.formUnion(stale.filter { $0.hasPrefix(LiveSyncRecords.cookies + "/") })
    }
    // Readable changes refused because another Mac sealed the account while they were on their way: kept, held
    // (`holdsSealed`) until this Mac has the key, then sent sealed. Not ones this Mac sealed.
    let sealedMeanwhile = !sealsRecords && (accountKeyID != nil || ledger.state.historyKeys.serverSealed)
    let heldForKey = sealedMeanwhile ? Set(rejected.filter { $0.reason == "invalid" }.compactMap { r -> String? in
      guard let collection = r.collection, let id = r.id, LiveSyncRecords.sealedFields[collection] != nil else { return nil }
      return LiveRecordKey(collection, Self.canonicalID(id)).string
    }) : []
    ledger.mutate { state -> Set<String> in
      for k in keys {
        if heldForKey.contains(k) { continue }
        if stale.contains(k), state.pending[k]?.cleared == true, sent[k]?.cleared != true { continue }
        // A set going up again as the server had it, refused with a wipe: the server still has none, so it goes again.
        if wiped, stale.contains(k), sent[k]?.restore == true { state.cookiesLost.insert(k) }
        if stale.contains(k), state.base[k]?.isDeleted == false, state.unapplied.insert(k).inserted {
          state.shown[k] = LiveSyncEngine.expectedFields(k, state)
        }
        state.pending[k] = nil
      }
      return keys
    }
    for r in rejected where r.reason != "stale" {
      Logger(subsystem: "com.dewbrowser.macos", category: "live-sync").notice("not synced (\(r.reason, privacy: .public)): \(r.collection ?? "?", privacy: .public)")
    }
    return keys
  }

  /// Every page after `after`, each taken in (and the state written) before the next is asked for: a long download
  /// picks up where it stopped. Returns the doorbell the last page named, and the keys of the rows that came.
  @discardableResult
  private func pullPages(after: Int, token: String, same: () -> Bool) async throws -> (doorbell: DewAPIClient.LivePage.Doorbell?, keys: Set<String>) {
    guard let ledger else { return (nil, []) }
    var cursor = after
    var keys = Set<String>()
    while same() {
      // Caught up again only once this pull reaches the end.
      caughtUp = false
      let page = try await api.pullRecords(after: cursor, sealing: true, token: token)
      serverAnswers += 1
      noteSeal(page)
      guard same() else { return (nil, keys) }
      if page.epoch != ledger.state.epoch { throw LiveEpochChanged() }
      noteSealed(page)
      noteFormat(page)
      noteCookiesCleared(page)
      if page.reset == true {
        if ledger.state.joining { ledger.mutate { $0.cursor = 0; return [] }; cursor = 0; continue }
        try await redownload(token: token, same: same)
        return (page.doorbell, keys)
      }
      keys.formUnion(try await take(page.records, cursor: page.cursor))
      writeState()
      cursor = page.cursor
      if !page.more { caughtUp = true; return (page.doorbell, keys) }
    }
    return (nil, keys)
  }

  /// A join, resumed where it stopped: the rest of the server's records (they win), then what only this Mac has goes
  /// up. A new Mac's untouched "Home" workspace gives way to the account's. When this Mac has workspaces or pages the
  /// account doesn't, and the account has a session, the join waits for `answerJoin` first (asked once per launch):
  /// nothing is applied or sent until then.
  private func finishJoin(token: String, same: () -> Bool) async throws {
    guard let ledger else { return }
    let doorbell = try await pullPages(after: ledger.state.cursor, token: token, same: same).doorbell
    guard same() else { return }
    // The account's rows are all here: a new Mac's Cookies switch follows the account's other Macs, once.
    carryCookiesIfDue()
    // From now on what the other Macs send rings, whether the join finishes now or
    // waits (for the key, its question, or another Mac's session after a Reset account). A Mac waiting for the key hears
    // the answer to its request, and the key, as they're sent, not at the next poll.
    ringable(doorbell, token: token)
    // A sealed account this Mac can't open yet: its sidebar isn't here, so the question would
    // count nothing and the join would combine without asking. The join waits for the key (nothing of this Mac's goes
    // up), and starts again once it has it (`repullDue`).
    // The key came during this very download (`repullDue`): rows it couldn't open earlier aren't here yet, so
    // the join waits for its restart rather than finishing on part of the account.
    guard !needsHistoryKey, !ledger.state.historyKeys.repullDue else { return }
    // A sealed account's epoch with no key yet (just after another Mac's Reset account, whose Mac sends it again or a new
    // one): a new Mac's join waits for it too. Joined, it would find the account keyless and make a key of its own
    // (the server's switch says to), and the Mac that reset would lose its own to it.
    let keylessEpoch = ledger.state.historyKeys.serverSealed && accountKeyID == nil && !ledger.state.historyKeys.wantsKey
    guard !(keylessEpoch && ledger.state.afterReset == nil) else { return }
    var choice = LiveJoinChoice.combine
    var asking: LiveJoinQuestion?
    if asksJoin != nil, let found = self.question(for: ledger.state, evenIfEmpty: true) {
      if found.account != .init() {
        asking = found
      } else if let since = ledger.state.afterReset {
        // Another Mac reset the account and hasn't sent its session yet: wait (nothing goes up), then ask anyway.
        guard askWhileEmpty || nowMS - since >= Self.resetWait * 1000 else { return }
        asking = found
      }
    }
    if let question = asking {
      guard let answer = joinAnswer, answer.ledger == ObjectIdentifier(ledger), answer.epoch == ledger.state.epoch else {
        joinQuestion = question
        if !joinAsked {
          joinAsked = true
          asksJoin?(question)
        }
        return
      }
      choice = answer.choice
      if choice == .useAccount {
        do {
          try await backUp()
        } catch {
          // Nothing changed: asked again.
          joinAnswer = nil
          if same() { asksJoin?(question) }
          throw error
        }
        guard same() else { return }
      }
    }
    joinAnswer = nil
    if joinQuestion != nil {
      joinQuestion = nil
      asksJoin?(nil)
    }
    if choice == .useAccount {
      // This Mac's own changes to the session give way: the account's records apply whole.
      ledger.mutate { state -> Set<String> in
        let keys = Set(state.pending.keys).union(state.held.keys).filter { LiveRecordKey(string: $0).map(Self.isSession) ?? false }
        for k in keys {
          state.pending[k] = nil
          state.held[k] = nil
        }
        return keys
      }
    } else if ledger.state.joinedFresh {
      let theirs = Set(ledger.state.base.filter { $0.key.hasPrefix(LiveSyncRecords.workspace + "/") && !$0.value.isDeleted }.keys
        .compactMap { LiveRecordKey(string: $0)?.id })
      if !theirs.isEmpty { dropUntouchedHome(theirs) }
    }
    askWhileEmpty = false
    let fresh = ledger.state.joinedFresh
    ledger.mutate { state -> Set<String> in
      state.joining = false
      state.joinedFresh = false
      state.afterReset = nil
      return []
    }
    // Everything at once, now that it's all here: what a record points at (a page's workspace and folder, a workspace's
    // profile) is there whatever order the rows came in.
    // This Mac's own items go first, so the account's land as they are (beside them, a page's order would be spaced
    // out again, and go up). No suspension until the account's are in: a window never shows the library between.
    let current = library.currentWorkspace
    let removed = choice == .useAccount ? removeOwnSession() : LiveSyncApplySummary()
    if fresh { cookieRestores.formUnion(ledger.state.unapplied.filter { $0.hasPrefix(LiveSyncRecords.cookies + "/") }) }
    await applyUnapplied(after: removed)
    // The workspace shown went: the account's first (not a private one, which the removal may have fallen back to).
    if choice == .useAccount, current.map({ !library.workspaces.contains($0) }) ?? true {
      let shown = library.regularVisibleWorkspaces
      library.currentWorkspace = shown.first { !$0.isPrivate } ?? shown.first
    }
    noteEverything()
  }

  /// A new Mac's untouched "Home" (its first launch's: only a New Page, no colors of its own).
  private func untouchedHomes() -> [Workspace] {
    library.workspaces.filter { ws in
      ws.title == "Home" && ws.icon == "🏠" && ws.onlyContainsFreshNewPage && ws.folders.isEmpty && ws.theme == nil && !ws.isSpecial
        && !ws.isPrivate
    }
  }

  private func dropUntouchedHome(_ theirs: Set<String>) {
    for ws in untouchedHomes() where !theirs.contains(ws.id.uuidString) {
      willRemoveWorkspaces?([ws])
      library.removeFromWorkspaces(ws)
      if library.currentWorkspace === ws { library.currentWorkspace = library.regularVisibleWorkspaces.first }
    }
  }

  // MARK: Joining with a session of this Mac's own

  /// What "Use your account's session" replaces: the sidebar. Profiles, sites, rules and settings merge as in
  /// "Combine"; history, cookies, private workspaces and the workspaces kept unsynced aren't records of it.
  nonisolated static let sessionCollections: Set<String> = [LiveSyncRecords.workspace, LiveSyncRecords.page, LiveSyncRecords.folder,
                                                            LiveSyncRecords.divider, LiveSyncRecords.favorite]

  nonisolated static func isSession(_ key: LiveRecordKey) -> Bool { sessionCollections.contains(key.collection) }

  /// The question a join asks, or nil when it doesn't matter: the account has workspaces or pages, and this Mac has
  /// some the account doesn't (an untouched Home doesn't count). A Mac whose session is all in the account already (one
  /// that loaded it before) has nothing to combine.
  /// `evenIfEmpty`: an account another Mac reset that has no session yet, asked about anyway.
  func question(for state: LiveSyncState, evenIfEmpty: Bool = false) -> LiveJoinQuestion? {
    var account = LiveJoinQuestion.Count()
    for (k, base) in state.base where !base.isDeleted && !LiveSyncRecords.isIncognitoStub(base.fields) {
      if k.hasPrefix(LiveSyncRecords.workspace + "/") { account.workspaces += 1 } else if k.hasPrefix(LiveSyncRecords.page + "/") { account.pages += 1 }
    }
    guard evenIfEmpty || account.workspaces + account.pages > 0 else { return nil }
    let homes = Set(untouchedHomes().map(\.id.uuidString))
    let mine = LiveSyncRecords.all(sources).keys.filter {
      ($0.collection == LiveSyncRecords.workspace && !homes.contains($0.id)) || $0.collection == LiveSyncRecords.page
    }
    guard mine.contains(where: { state.base[$0.string] == nil }) else { return nil }
    let workspaces = mine.filter { $0.collection == LiveSyncRecords.workspace }.count
    return LiveJoinQuestion(mac: .init(workspaces: workspaces, pages: mine.count - workspaces), account: account, epoch: state.epoch)
  }

  /// The join's answer: the sync that's waiting for it goes on ("Combine": the plain merge; "Use your account's
  /// session": a backup, then the account's session replaces this Mac's). `question`: the one the answer was given to.
  /// One asked before a reset doesn't answer for the reset account: it's shown again, with that account's counts.
  public func answerJoin(_ choice: LiveJoinChoice, to question: LiveJoinQuestion) {
    guard isActive, !isStopped, let ledger, let current = joinQuestion, joinAnswer == nil else { return }
    guard question.epoch == current.epoch, current.epoch == ledger.state.epoch else {
      asksJoin?(current)
      return
    }
    joinAnswer = (ObjectIdentifier(ledger), current.epoch, choice)
    Task { await syncNow() }
  }

  /// After another Mac's "Reset account": the join waits for that Mac's session (nothing of this Mac's goes up).
  public var waitsForResetAccount: Bool { ledger.map { $0.state.joining && $0.state.afterReset != nil && joinQuestion == nil } ?? false }

  /// "Sync now" during that wait: the next sync asks, whatever the account has.
  public func askWhileWaiting() {
    if waitsForResetAccount { askWhileEmpty = true }
    if waitsForShelves { meetShelvesNow = true }
  }

  /// Shelves wait to meet the account's for another Mac's first upload to finish (`meetShelves`).
  public var waitsForShelves: Bool { shelvesWaitSince != nil && ledger?.state.shelvesJoined == false }

  /// "Reset account" here, about to clear the account (`done: false`: it failed). The epoch change that follows is this
  /// Mac's own: it joins the new epoch at once, without waiting. Saved, so a quit in between doesn't make it wait. With
  /// live sync off, it's written to this data's saved state for when it next runs.
  /// A sealed account stays sealed and keeps its key: this Mac sends the same
  /// key and recovery wrap into the new epoch, and the other Macs carry on with no approval. `newKey`, or a Mac without
  /// the account's key: a new key, which every other device is let in to again (Allow or the new recovery code).
  /// `made`: the new key this Mac made for the reset (`resetAccount`), kept across the epoch change as the new epoch's.
  public func resettingAccount(done: Bool = true, newKey: Bool = false, made: SyncKey? = nil) {
    resetMarks += 1
    if let ledger {
      let sealed = resetKeepsKey != nil
      let keeps = done && resetKeepsKey == true && !newKey ? historyKey?.id : nil
      ledger.mutate { state -> Set<String> in
        state.resetHere = done
        // An account that was sealed stays so after a Reset account from any Mac: the new epoch gets a key.
        if done, sealed { state.historyKeys.wantsKey = true }
        if !done { state.historyKeys.wantsKey = false }
        state.historyKeys.kept = keeps
        if done, let made {
          state.historyKeys.kept = made.id
          state.historyKeys.making = made.id
        }
        return []
      }
      writeState()
    } else if let database = session?.database {
      let record = LiveMetaRecord(key: LiveMetaRecord.resetHere, value: done ? "1" : nil)
      Task.detached { try? await database.writer.write { db in try record.upsert(db) } }
    }
  }

  /// A "Reset account" noted before this launch (or before an account switch) whose request never reached the server
  /// (quit or killed while it was on its way, or failed after the switch): the first sync reached the server (a refused
  /// token doesn't count) and found the same epoch, and no request can still be on its way, so the note goes. Kept, it would take a later reset on another Mac for this
  /// Mac's own, and send this Mac's session into the emptied account first.
  private func dropStaleResetNote(from loaded: LiveSyncState, marks: Int) {
    guard loaded.resetHere, marks == resetMarks, lastError == nil, let ledger, ledger.state.resetHere,
          ledger.state.epoch != nil, ledger.state.epoch == loaded.epoch else { return }
    ledger.mutate { state -> Set<String> in
      state.resetHere = false
      return []
    }
    writeState()
  }

  /// The database as it is, before "Use your account's session" changes it (`SessionBackup`).
  private func backUp() async throws {
    guard let session else { return }
    await session.waitForWrites()
    guard let directory = backupDirectory ?? SessionBackup.directory(beside: session.database) else { return }
    let url = try await SessionBackup.copy(session.database, to: directory, now: now())
    Logger(subsystem: "com.dewbrowser.macos", category: "live-sync").notice("backed up before the account's session: \(url.lastPathComponent, privacy: .public)")
  }

  /// Before the account's records go in: this Mac's workspaces, pages, folders, dividers and favorites the account
  /// doesn't have go (private and kept-unsynced workspaces aren't records, and stay).
  /// A workspace another Mac turned incognito (its record a stub), or one kept unsynced already, stays with everything
  /// in it, as in "Combine". This Mac's own "always open in" rules for the workspaces that go, go with them.
  private func removeOwnSession() -> LiveSyncApplySummary {
    var summary = LiveSyncApplySummary()
    guard let ledger else { return summary }
    let state = ledger.state
    var kept = Set<String>()
    for ws in library.workspaces + library.archivedWorkspaces {
      let id = ws.id.uuidString
      let stub = state.base[LiveRecordKey(LiveSyncRecords.workspace, id).string].map { !$0.isDeleted && LiveSyncRecords.isIncognitoStub($0.fields) }
      guard stub == true || state.detached.contains(id) else { continue }
      kept.insert(LiveRecordKey(LiveSyncRecords.workspace, id).string)
      for tab in ws.tabs { kept.insert(LiveRecordKey(LiveSyncRecords.page, tab.id.uuidString).string) }
      for folder in ws.folders {
        kept.insert(LiveRecordKey(LiveSyncRecords.folder, folder.id.uuidString).string)
        for d in folder.dividers { kept.insert(LiveRecordKey(LiveSyncRecords.divider, d.id.uuidString).string) }
      }
    }
    var plan = LiveApplyPlan()
    // The server's row under the key the state has it by (format 0: the names before; format 1: either, until it moved).
    func onServer(_ key: LiveRecordKey) -> Bool {
      ([LiveSyncNames.wire(key, format: state.wireFormat)] + (state.wireFormat >= 1 ? LiveSyncNames.earlier(key, in: state) : []))
        .contains { state.base[$0.string]?.isDeleted == false }
    }
    for key in LiveSyncRecords.all(sources).keys where Self.isSession(key) && !kept.contains(key.string) && !onServer(key) {
      plan.deletes.insert(key)
    }
    let gone = Set(plan.deletes.filter { $0.collection == LiveSyncRecords.workspace }.map(\.id))
    for rule in library.linkRules where gone.contains(rule.workspaceID.uuidString)
      && state.base[LiveRecordKey(LiveSyncRecords.rule, rule.id.uuidString).string]?.isDeleted != false {
      plan.deletes.insert(LiveRecordKey(LiveSyncRecords.rule, rule.id.uuidString))
    }
    apply(plan, summary: &summary)
    return summary
  }

  /// The cursor is older than a delete the server pruned: everything again, page by page, and what the server no longer
  /// has goes here (unless it was made here and never reached the server: that goes up). Not resumable: stopped half-way, the deletes it would have found wait for
  /// the next floor the cursor falls under.
  private func redownload(token: String, same: () -> Bool) async throws {
    guard let ledger else { return }
    var present = Set<String>()
    var cursor = 0
    while true {
      guard same() else { return }
      let page = try await api.pullRecords(after: cursor, sealing: true, token: token)
      serverAnswers += 1
      guard same(), page.reset != true else { return }
      if page.epoch != ledger.state.epoch { throw LiveEpochChanged() }
      noteSealed(page)
      noteFormat(page)
      noteCookiesCleared(page)
      present.formUnion(try await take(page.records, cursor: nil))
      cursor = page.cursor
      if !page.more { break }
    }
    // Without the account's key the sealed cookie sets can't be read: their absence here isn't a delete. Nor is a cookie
    // set the server says it deleted (`cookiesLost`): its row stays, and it goes up again with its own time
    // (`LiveSyncEngine.restoreLostCookies`), not as a new set made now over a delete.
    let gone = ledger.state.base.keys.filter { !present.contains($0) && ledger.state.pending[$0]?.create != true && !ledger.state.cookiesLost.contains($0) }
      .filter { key in !(needsHistoryKey && LiveSyncRecords.sealedFields.keys.contains { key.hasPrefix($0 + "/") }) }
      .compactMap(LiveRecordKey.init(string:))
    let missing = gone.map { LiveRow(collection: $0.collection, id: $0.id, seq: 0, device: "", deleted: true, deletedAt: 0) }
    try await take(missing, cursor: cursor)
  }

  /// Takes the server's rows in: history visits and cleared ranges go to the history store now; the rest waits to be
  /// applied (`unapplied`) until the sync, or the whole join, has them all. Returns the keys of the rows.
  @discardableResult
  private func take(_ rows: [LiveRow], cursor: Int?) async throws -> Set<String> {
    guard let ledger else { return [] }
    // The key rows first: the answer that confirms this Mac's key can carry readable rows too, which must be noted to
    // go up sealed (`openIn`).
    noteKeys(rows.filter { $0.collection == LiveSyncRecords.syncKey }.map(Self.canonical))
    // Join requests to the key-request model, never the model's records.
    let requests = rows.filter { $0.collection == SyncJoin.collection }
    if !requests.isEmpty, let accountID,
       let key = keyRequests.take(requests, account: accountID.uuidString, key: sealsRecords ? historyKey : nil, keyID: accountKeyID) {
      await adoptKey(key, method: "allow")
      // Another pass downloads what's sealed, now readable, and deletes the request.
      runAgain = true
    }
    // The visits that came readable (from before the account was sealed), told apart before `openIn` gives sealed ones
    // their own ids back.
    let readableVisitIDs = Set(rows.filter { $0.collection == LiveSyncRecords.visit && !SyncKey.isOpaqueID($0.id) }.map { Self.canonicalID($0.id) })
    let rows = rows.filter { $0.collection != SyncJoin.collection }.compactMap(openIn).map(Self.canonical).map(keepingScrubbed)
    if !cameReadable.isEmpty {
      let came = cameReadable
      cameReadable = []
      ledger.mutate { state -> Set<String> in
        state.historyKeys.cameReadable.formUnion(came)
        return []
      }
    }
    if rows.contains(where: { !$0.device.isEmpty && $0.device != config.deviceID }) { onAnotherMac?() }
    let visits = rows.filter { $0.collection == LiveSyncRecords.visit && !$0.deleted && $0.device != config.deviceID }
    let clears = rows.filter { $0.collection == LiveSyncRecords.historyClear && !$0.deleted && $0.device != config.deviceID }
    let kept = rows.filter { $0.collection != LiveSyncRecords.visit && $0.collection != LiveSyncRecords.syncKey }
    if let history {
      let inserted = try await history.insertSyncedVisits(visits.compactMap(Self.visit))
      // Another Mac's visits that came readable while this Mac seals: sent again, sealed. Only those: one that came
      // sealed is the other Mac's as it is (sent again, every visit a new Mac downloads would go back up).
      let readableVisits = visits.filter { readableVisitIDs.contains($0.id) }.map(\.id)
      if holdsAccountKey, !readableVisits.isEmpty {
        try await history.markUnsynced(readableVisits)
        visitsPending = true
      }
      // What was synced then goes; this Mac's history the other Mac never had stays.
      for row in clears {
        guard let until = row.fields["until"]?.number else { continue }
        try await history.clearSyncedVisits(from: Date(timeIntervalSince1970: row.fields["from"]?.number ?? 0),
                                            until: Date(timeIntervalSince1970: until))
      }
      if inserted > 0 || !clears.isEmpty { historyTaken = true }
      if !clears.isEmpty { onHistoryCleared?() }
    }
    // This Mac's own keyboard settings came back as the account's: they met (its remaps, waiting, go up now). Its own
    // also when another Mac wrote the row last but it holds a value this Mac sent (a push whose answer was lost).
    let ownCommands = sources.shortcuts != nil && !ledger.state.commandsJoined && kept.contains {
      $0.key == LiveSyncRecords.commandSettingsKey && !$0.deleted
        && LiveSyncRecords.isOwn($0, device: config.deviceID, pending: ledger.state.pending[LiveSyncRecords.commandSettingsKey.string])
    }
    ledger.mutate { state -> (keys: Set<String>, result: Void) in
      _ = LiveSyncEngine.receive(kept, state: &state)
      for row in kept where row.collection == LiveSyncRecords.historyClear { state.unapplied.remove(row.key.string) }
      if let cursor { state.cursor = max(state.cursor, cursor) }
      if ownCommands { state.commandsJoined = true }
      return (Set(kept.map { $0.key.string }), ())
    }
    if ownCommands { noteCommands() }
    return Set(rows.map { $0.key.string })
  }

  /// A row's id as this Mac writes ids (`UUID.uuidString`), when it's a UUID.
  nonisolated static func canonicalID(_ id: String) -> String { UUID(uuidString: id)?.uuidString ?? id }

  nonisolated static func canonical(_ row: LiveRow) -> LiveRow {
    var row = row
    row.id = canonicalID(row.id)
    return row
  }

  /// What was taken in and isn't applied yet goes to the model and the engine's cookies; what they can't take (a page
  /// of a workspace this Mac doesn't have, cookies of a profile it doesn't have yet) is tried again after the next sync.
  /// `earlier`: what this sync changed already, told to the app with the rest.
  private func applyUnapplied(after earlier: LiveSyncApplySummary = LiveSyncApplySummary()) async {
    guard let ledger, !ledger.state.joining else { return }
    // Edits still in the session store's write delay are noted first (`diff` against `shown`), so the rows below don't
    // overwrite them: a pull writes the state after each page, but a push's answer (its own echo included) came with
    // nothing written since, and a rename made while the push was on its way was put back.
    if !ledger.state.unapplied.isEmpty { session?.flush() }
    openLearned()
    reopenLearnedSiteSearch()
    var summary = earlier
    summary.historyChanged = historyTaken
    historyTaken = false
    var plan = LiveSyncEngine.unappliedPlan(ledger.state)
    let cookiePlan = plan.only(LiveSyncRecords.cookies)
    plan.drop([LiveSyncRecords.cookies, LiveSyncRecords.historyClear])
    // The account's Shelves wait for this Mac's to meet them (`meetShelves` applies them then), so a half-arrived upload
    // never shows beside this Mac's own rows.
    if !ledger.state.shelvesJoined { plan.drop([LiveSyncRecords.bookmark]) }
    let detached = ledger.state.detached
    let joiningCommands = joinsCommands(&plan)
    // A remap row of this Mac's own keys without their `saved` copy (sent by an earlier build) keeps the mark here
    // (`applyCommands`): the copy goes up now, not with the next edit.
    let remaps = plan.upserts.keys.contains { $0.collection == LiveSyncRecords.remap }
    apply(plan, summary: &summary)
    noteSiteSearchJoined()
    if joiningCommands {
      ledger.mutate { state -> Set<String> in
        state.commandsJoined = true
        return []
      }
    }
    if joiningCommands || remaps {
      noteCommands()
      writeState()
    }
    // A workspace made normal again on another Mac: the synced one wins over the copy kept here, so pages, folders
    // and dividers closed there meanwhile go here too, instead of going up again.
    let reattached = detached.subtracting(ledger.state.detached)
    if !reattached.isEmpty { apply(closedThere(in: reattached), summary: &summary) }
    if !summary.changedWorkspaceProfiles.isEmpty { didChangeWorkspaceProfiles?(summary.changedWorkspaceProfiles) }
    // After the profiles: a set of a profile that came in this sync has it now.
    if !cookiePlan.isEmpty, let cookies, syncsCookies {
      var result = LiveApplyResult()
      let version = cookiePreferenceVersion
      // The engine's cookie calls go on after a cancel: each write checks live sync still runs for this data (an
      // account switch stops it while a read is under way), and what wasn't written stays unapplied.
      let proceed = { [weak self] in
        self?.isStopped == false && self?.isActive == true && self?.ledger === ledger && self?.syncsCookies == true
          && self?.cookiePreferenceVersion == version
      }
      // This Mac's own sets coming back aren't written (`LiveCookies.apply`), except a refused wipe's and a fresh join's
      // (`cookieRestores`).
      // A set this Mac sent again sealed before writing it here (the migration, with Cookies off) isn't one of its own.
      let resealed = ledger.state.historyKeys.resealedCookies
      let ownSets = Set(cookiePlan.upserts.keys.filter {
        !cookieRestores.contains($0.string) && !resealed.contains($0.string) && ledger.state.base[$0.string]?.device == config.deviceID
      })
      if !ownSets.isEmpty {
        Logger(subsystem: "com.dewbrowser.macos", category: "live-sync")
          .notice("cookies: \(ownSets.count, privacy: .public) of this Mac's own sets came back, not written")
      }
      let (failed, stored) = await cookies.apply(cookiePlan, profiles: library.profiles, ownSets: ownSets, while: proceed)
      guard isActive, self.ledger === ledger else { return }
      if proceed() {
        // A set written all the same is done with once written; one that wasn't stays so when it's tried again.
        cookieRestores.subtract(cookiePlan.upserts.keys.filter { !failed.contains($0) }.map(\.string))
        result.failed = failed
        // What the engine stored otherwise than sent stays this Mac's own (held), not its change.
        for key in stored.keys { result.declined[key] = [LiveCookies.field] }
        let planned = Set(cookiePlan.upserts.keys).union(cookiePlan.deletes)
        ledger.mutate { state -> Set<String> in
          state.historyKeys.resealedCookies.subtract(planned.filter { !failed.contains($0) }.map(\.string))
          LiveSyncEngine.applied(result, planned: planned, local: stored, state: &state)
          return Set(stored.keys.map(\.string))
        }
      }
    }
    if !summary.isEmpty || summary.historyChanged { didApply?(summary) }
  }

  /// Another Mac's keyboard settings are the account's, and this Mac's haven't met them yet (`commandsJoined`): the
  /// first Mac's keyboard wins whole, so this Mac's remaps the account
  /// doesn't have go with the account's settings coming in, instead of going up. Returns whether `plan` joins them.
  private func joinsCommands(_ plan: inout LiveApplyPlan) -> Bool {
    guard let ledger, let shortcuts = sources.shortcuts, !ledger.state.commandsJoined,
          plan.upserts[LiveSyncRecords.commandSettingsKey] != nil else { return false }
    // This Mac's own first values still to go up (newer than the row's): its own returning row decides.
    if ledger.state.pending[LiveSyncRecords.commandSettingsKey.string]?.fields.isEmpty == false { return false }
    for id in shortcuts.settings.settings.remappedCommands.keys {
      let key = LiveRecordKey(LiveSyncRecords.remap, id)
      if plan.upserts[key] == nil, ledger.state.base[key.string].map(\.isDeleted) ?? true { plan.deletes.insert(key) }
    }
    return true
  }

  /// The items here of `workspaces` whose records the server has deleted.
  private func closedThere(in workspaces: Set<String>) -> LiveApplyPlan {
    var plan = LiveApplyPlan()
    guard let ledger else { return plan }
    func deleted(_ key: LiveRecordKey) -> Bool { ledger.state.base[key.string]?.isDeleted == true }
    for ws in library.workspaces + library.archivedWorkspaces where workspaces.contains(ws.id.uuidString) {
      for tab in ws.tabs where deleted(LiveRecordKey(LiveSyncRecords.page, tab.id.uuidString)) {
        plan.deletes.insert(LiveRecordKey(LiveSyncRecords.page, tab.id.uuidString))
      }
      for folder in ws.folders {
        if deleted(LiveRecordKey(LiveSyncRecords.folder, folder.id.uuidString)) { plan.deletes.insert(LiveRecordKey(LiveSyncRecords.folder, folder.id.uuidString)) }
        for d in folder.dividers where deleted(LiveRecordKey(LiveSyncRecords.divider, d.id.uuidString)) {
          plan.deletes.insert(LiveRecordKey(LiveSyncRecords.divider, d.id.uuidString))
        }
      }
    }
    return plan
  }

  private func apply(_ incoming: LiveApplyPlan, summary: inout LiveSyncApplySummary) {
    guard let ledger, !incoming.isEmpty else { return }
    // Under the names now (`LiveSyncNames`): records from before format 1, and the moves' deletes, which never take an
    // item the server still has under its other key.
    let plan = LiveSyncNames.current(incoming, keys: ledger.state.base.keys) { key in ledger.state.base[key.string] }
    var applier = LiveSyncApplier(sources: sources)
    applier.extensionsUnion = ledger.state.webextUnion
    applier.siteSearchUnion = LiveSyncRecords.isSiteSearchFirstSync(ledger.state)
    if let willRemoveTabs { applier.willRemoveTabs = willRemoveTabs }
    if let willRemoveWorkspaces { applier.willRemoveWorkspaces = willRemoveWorkspaces }
    if let isLoaded { applier.isLoaded = isLoaded }
    if let openAgentThread { applier.openAgentThread = openAgentThread }
    if let deleteAgentThread { applier.deleteAgentThread = deleteAgentThread }
    if let archiveAgentThread { applier.archiveAgentThread = archiveAgentThread }
    // Gone for good: deleted on the server, or (once a pull reached the end) on neither this Mac nor the server: a push
    // sends folders first, so one not there by then was never synced (refused) or its delete was pruned.
    let caughtUp = caughtUp
    applier.isDeletedOnServer = { [weak ledger] key in
      guard let base = ledger?.state.base[key.string] else { return caughtUp }
      return base.isDeleted
    }
    let (applierResult, applied) = applier.apply(plan)
    // By the keys and fields the state has (under format 0, the names before).
    let result = LiveSyncNames.wire(applierResult, format: wire)
    let touched = Set(result.declined.keys).union(result.failed)
    var local: [LiveRecordKey: LiveFields] = [:]
    for key in touched {
      local[key] = LiveSyncRecords.record(for: LiveSyncNames.current(key), in: sources).map {
        LiveSyncNames.wire($0, in: LiveSyncNames.current(key).collection, format: wire)
      }
      // An extension's as it's sent once the row is applied: against the row.
      if key.collection == LiveSyncRecords.webext, let fields = local[key] {
        local[key] = outgoingExtension(key, fields, against: ledger.state.base[key.string].flatMap { $0.isDeleted ? nil : $0.fields })
      }
    }
    local = keepingUnknown(local)
    let planned = Set(plan.upserts.keys).union(plan.deletes).union(incoming.upserts.keys).union(incoming.deletes)
    ledger.mutate { state -> Set<String> in
      LiveSyncEngine.applied(result, planned: planned, local: local, state: &state)
      return Set(touched.map(\.string))
    }
    // The model's changes are written now, with the state: compared with the rows just taken in, they're nothing new.
    writeState()
    summary.created += applied.created
    summary.changed += applied.changed
    summary.deleted += applied.deleted
    summary.deletedProfiles += applied.deletedProfiles
    summary.changedWorkspaceProfiles.formUnion(applied.changedWorkspaceProfiles)
    summary.sitesChanged = summary.sitesChanged || applied.sitesChanged
    summary.republish.formUnion(applied.republish)
    // Names from before came in (an account not moved yet, a version from before): this Mac moves them now, as a launch
    // would, rather than leave both keys on the server until then.
    if wire >= 1, LiveSyncNames.hasEarlierNames(incoming) {
      noteAll()
      if ledger.state.hasPending { schedulePush(urgent: false) }
    }
  }

  // MARK: History

  private func pendingVisits(limit: Int) async throws -> [HistoryStore.SyncedVisit] {
    guard visitsPending, limit > 0, let history else { return [] }
    // All of it: history syncs for good.
    let visits = try await history.unsyncedVisits(since: .distantPast, limit: limit)
    if visits.count < limit { visitsPending = false }
    return visits
  }

  static func change(_ v: HistoryStore.SyncedVisit) -> LiveChange {
    let at = (v.time.timeIntervalSince1970 * 1000).rounded()
    let fields: [String: [LiveValue]] = ["url": [.string(v.url), .number(at)], "title": [LiveValue(v.title), .number(at)],
                                         "time": [.number(v.time.timeIntervalSince1970), .number(at)]]
    return LiveChange(collection: LiveSyncRecords.visit, id: v.uuid, set: fields, create: true)
  }

  /// A server's visit row (opened, `openIn`) as history.
  static func visit(_ row: LiveRow) -> HistoryStore.SyncedVisit? {
    guard let url = row.fields["url"]?.string, let time = row.fields["time"]?.number else { return nil }
    return HistoryStore.SyncedVisit(uuid: row.id, url: url, title: row.fields["title"]?.string, time: Date(timeIntervalSince1970: time))
  }

  // MARK: Sealing at the API's edge

  /// This Mac's join waits for the account's key: the account is sealed (or its epoch waits for a key) and this Mac
  /// has none.
  private var joinWaitsForKey: Bool {
    ledger?.state.joining == true && historyKey == nil && (accountKeyID != nil || ledger?.state.historyKeys.serverSealed == true)
  }

  /// The account's records are sealed, this Mac has the key, and the server has confirmed it's the account's.
  private var sealsRecords: Bool {
    guard let historyKey else { return false }
    return accountKeyID == historyKey.id && ledger?.state.historyKeys.serverKeyID == historyKey.id
  }
  /// Sealed collections wait: the account is (or is about to be) sealed and this Mac can't seal for it yet (no key, or
  /// its key not confirmed by the server), or this Mac seals and the key isn't made yet. With `sync.encryptedHistory`
  /// on, nothing readable goes into a sealed field.
  /// Changes to sealed collections wait: the account is sealed and this Mac can't seal for it yet (no key here, or not
  /// confirmed), or it's to make the key, or the server says the account is sealed with no key in this epoch yet (after
  /// Reset account: the server takes nothing of them until a Mac sends the new key).
  private var holdsSealed: Bool {
    (accountKeyID != nil && !sealsRecords) || (accountKeyID == nil && (makesKey || ledger?.state.historyKeys.serverSealed == true))
  }

  /// The server knows format 1, or the account is on it (`LiveSyncFormat.wire`): this Mac's records go up under the
  /// names now from here on. What it has under the names before (its rows and its changes not sent) moves once this
  /// exchange is in (`movesReady`), as on a Mac updated from an older Dew (`LiveSyncNames`).
  private func noteFormat(_ page: DewAPIClient.LivePage) {
    guard let ledger else { return }
    let format = LiveSyncFormat.wire(after: page, had: ledger.state.wireFormat)
    if format != ledger.state.wireFormat { useFormat(format) }
  }

  /// What the server says of its deletion of the account's cookie sets (`LiveSyncEngine.noteCookiesCleared`): before the
  /// page's rows are taken.
  private func noteCookiesCleared(_ page: DewAPIClient.LivePage) {
    guard let ledger, page.cookiesCleared != nil, page.cookiesCleared != ledger.state.cookiesCleared else { return }
    ledger.mutate { state -> Set<String> in
      LiveSyncEngine.noteCookiesCleared(page.cookiesCleared, state: &state)
      return []
    }
  }

  private func useFormat(_ format: Int) {
    guard let ledger else { return }
    ledger.mutate { state -> Set<String> in
      state.wireFormat = format
      return []
    }
    movesReady = false
  }

  /// Keeps what the server says of the account's sealing (`historyKeys.serverSealed`).
  private func noteSealed(_ page: DewAPIClient.LivePage) {
    guard let ledger, ledger.state.historyKeys.serverSealed != (page.sealed == true) else { return }
    ledger.mutate { state -> Set<String> in
      state.historyKeys.serverSealed = page.sealed == true
      return []
    }
  }
  /// This Mac makes the account's key when it has none: the server's switch for the account (`serverSeals`),
  /// `sync.encryptedHistory` on (dev copies, tests), or Reset account here on a sealed account.
  private var makesKey: Bool { sealsHistory || serverSeals || ledger?.state.historyKeys.wantsKey == true }
  /// This Mac holds the key the account is sealed with (or is about to be: made here, not confirmed yet).
  private var holdsAccountKey: Bool { historyKey != nil && accountKeyID == historyKey?.id }
  /// Opaque ids back to the model's, learned when sealing and opening.
  @ObservationIgnored private var plainIDs: [String: String] = [:]
  /// Records of sealed collections that came readable in the page being taken, collected by `openIn` and kept in
  /// `historyKeys.cameReadable` (`take`).
  @ObservationIgnored private var cameReadable = Set<String>()

  /// A change as it goes up (`LiveSyncRecords.sealedFields`): each sealed field's value sealed for its record and field,
  /// the id opaque where it would say something; times, compare-and-set and the rest as they are. Unsealed while the
  /// account isn't (or the change's collection isn't sealed).
  private func sealOut(_ change: LiveChange) -> LiveChange {
    guard let sealed = LiveSyncRecords.sealedFields[change.collection], sealsRecords, let historyKey else { return change }
    var out = change
    let opaque = LiveSyncRecords.opaqueIDs.contains(change.collection)
    if opaque {
      out.id = historyKey.opaqueID(change.collection, change.id)
      plainIDs[out.id] = change.id
    }
    if let set = change.set {
      var fields = set
      for (field, pair) in set where sealed.contains(field) && pair.count == 2 && pair[0] != .null {
        let value = historyKey.seal(pair[0], collection: change.collection, id: out.id, field: field, plainID: opaque ? change.id : nil)
        fields[field] = [.string(value), pair[1]]
      }
      // A sealed cookie set says beside it whether it's empty, so the server still finds a wipe (`cookieWipe`): no more than
      // an empty readable set would say.
      if change.collection == LiveSyncRecords.cookies, let pair = set[LiveCookies.field], pair.count == 2 {
        var empty = false
        if case .array(let list) = pair[0] { empty = list.isEmpty }
        fields["empty"] = [.bool(empty), pair[1]]
      }
      out.set = fields
    }
    return out
  }

  /// Rows a build that didn't know their collection kept as they came (`AppDatabase.applyLearnedRecords`): on a sealed
  /// account their sealed fields are still sealed. Opened with the account's key before they're applied; without it, or
  /// under another key, they stay as they are and wait (the applier refuses sealed text).
  private func openLearned() {
    guard let ledger, let historyKey else { return }
    ledger.mutate { state -> Set<String> in
      var opened: Set<String> = []
      for k in state.unapplied {
        guard let key = LiveRecordKey(string: k), let sealed = LiveSyncRecords.sealedFields[key.collection], !SyncKey.isOpaqueID(key.id),
              var base = state.base[k], !base.isDeleted else { continue }
        var all = true, any = false
        for (field, value) in base.fields where sealed.contains(field) && SyncKey.isSealed(value) {
          guard let text = value.string, let open = historyKey.open(text, collection: key.collection, id: key.id, field: field) else {
            all = false
            break
          }
          base.fields[field] = open.value
          any = true
        }
        if any, all {
          state.base[k] = base
          opened.insert(k)
        }
      }
      return opened
    }
  }

  /// A server row as the model knows it: sealed fields opened, an opaque id back to its own; nil when this Mac can't
  /// (no key: the row waits, and is never taken as a delete). A row from before the account was sealed comes as it is.
  private func openIn(_ row: LiveRow) -> LiveRow? {
    // A sealed cookie set's `empty` is for the server only (`sealOut`).
    var row = row
    if row.collection == LiveSyncRecords.cookies { row.fields["empty"] = nil }
    guard let sealed = LiveSyncRecords.sealedFields[row.collection] else { return row }
    // An account that isn't sealed has only readable values, whatever they look like (a title "e1.…" is a title).
    guard accountKeyID != nil || ledger?.state.historyKeys.serverSealed == true else { return row }
    // A join waiting for the key takes nothing of a sealed collection: not what's sealed (it can't be opened), and not
    // what's still readable on the server from before the account was sealed (until the first Mac has sealed it again
    // and the scrub empties the rest), which would otherwise be kept on this Mac (its history, its saved copy of the
    // account's rows) before anyone let it in, and stay if nobody does. It all comes when the join starts over with the
    // key. (A Mac that joined while the account was readable already has its data, and still takes it.)
    if joinWaitsForKey { return nil }
    let opaque = SyncKey.isOpaqueID(row.id)
    guard opaque || row.fields.contains(where: { sealed.contains($0.key) && SyncKey.isSealed($0.value) }) else {
      // Readable, in an account this Mac holds the key to: sent again sealed (visits through their own list).
      if holdsAccountKey, row.collection != LiveSyncRecords.visit, !row.deleted, row.fields.contains(where: { sealed.contains($0.key) && $0.value != .null }) {
        // Under the key the state keeps it by (`canonical`: ids as the model writes them).
        cameReadable.insert(Self.canonical(row).key.string)
      }
      return row
    }
    guard let historyKey else { return nil }
    var out = row
    var plain: String?
    for (field, value) in row.fields where sealed.contains(field) && SyncKey.isSealed(value) {
      guard let text = value.string, let opened = historyKey.open(text, collection: row.collection, id: row.id, field: field) else { return nil }
      out.fields[field] = opened.value
      plain = plain ?? opened.plainID
    }
    if opaque {
      // The id sealed inside must be the one the row is under (a row moved to another id doesn't open).
      guard let id = plain ?? plainID(row.collection, row.id, key: historyKey), historyKey.opaqueID(row.collection, id) == row.id else { return nil }
      plainIDs[row.id] = id
      out.id = id
    }
    return out
  }

  /// A version's record from a restore's answer (`LiveVersions.opened`, for `addBack`): sealed fields opened with the
  /// account's key; nil when this Mac can't open it (no key, another key, a record moved), so no sealed text is ever
  /// shown. Unlike `openIn`, nothing is noted to go up: the records are of a workspace private here.
  func openedRestored(_ record: LiveRestoreResult.Record) -> LiveRestoreResult.Record? {
    guard let sealed = LiveSyncRecords.sealedFields[record.collection] else { return record }
    guard !SyncKey.isOpaqueID(record.id) else { return nil }
    var out = record
    for (field, value) in record.fields where sealed.contains(field) && SyncKey.isSealed(value) {
      guard let historyKey, let text = value.string,
            let opened = historyKey.open(text, collection: record.collection, id: record.id, field: field) else { return nil }
      out.fields[field] = opened.value
    }
    return out
  }

  /// A sealed field the server's scrub emptied (null at time 0) that this Mac still has a value for keeps it: a Mac
  /// with the account's key sends it again sealed (`cameReadable`), one without keeps it and sends it once it has the
  /// key.
  private func keepingScrubbed(_ row: LiveRow) -> LiveRow {
    guard !row.deleted, let sealed = LiveSyncRecords.sealedFields[row.collection], let base = ledger?.state.base[row.key.string],
          !base.isDeleted else { return row }
    var out = row
    for field in sealed where row.fields[field] == .null && (row.times[field] ?? 0) == 0 {
      guard let kept = base.fields[field], kept != .null else { continue }
      out.fields[field] = kept
      // Resealed once this Mac seals (now, or when the key comes).
      cameReadable.insert(row.key.string)
    }
    return out
  }

  /// An opaque id's own, from what was sealed or opened here, else from the records of that collection this Mac has
  /// (a tombstone has no field to open).
  private func plainID(_ collection: String, _ opaqueID: String, key: SyncKey) -> String? {
    if let known = plainIDs[opaqueID] { return known }
    for k in ledger.map({ Array($0.state.base.keys) }) ?? [] where k.hasPrefix(collection + "/") {
      let plain = String(k.dropFirst(collection.count + 1))
      plainIDs[key.opaqueID(collection, plain)] = plain
    }
    return plainIDs[opaqueID]
  }

  private func plainRejected(_ r: DewAPIClient.LivePage.Rejected) -> DewAPIClient.LivePage.Rejected {
    guard let id = r.id, let plain = plainIDs[id] else { return r }
    var out = r
    out.id = plain
    return out
  }

  /// This Mac's key lost to another Mac's in the same epoch (both turned sealing on at once): it goes, and everything
  /// is downloaded again for the account's key (whose row this Mac may have taken before), and then the code.
  private func lostKeyRace() {
    guard let ledger, let accountID else { return }
    // Set aside, not deleted: if the server named the other key by mistake, this one isn't lost.
    if let historyKey { setAside(historyKey, account: accountID) }
    historyKey = nil
    ledger.mutate { state -> Set<String> in
      state.historyKeys = LiveSyncState.HistoryKeys()
      state.historyKeys.repullDue = true
      return []
    }
    mirrorKeys()
  }

  // MARK: The account's key

  /// A record of a sealed collection marked to go up whole, so each sealed field goes sealed: the server's fields this
  /// Mac's pending change doesn't already carry are added to it (a change already pending keeps its own newer values).
  nonisolated static func reseal(_ k: String, base: LiveSyncState.Base, at: Double, state: inout LiveSyncState) {
    // One deleted here goes as its delete.
    guard state.pending[k]?.delete == nil else { return }
    var pending = state.pending[k] ?? LiveSyncState.Pending()
    pending.create = true
    if k.hasPrefix(LiveSyncRecords.cookies + "/") {
      if pending.base == nil { pending.base = base.times[LiveCookies.field] ?? 0 }
      // Not written here yet (Cookies off): once it goes up, the server's row names this Mac, but the set is still to be
      // written here when cookie sync applies it.
      if state.unapplied.contains(k) { state.historyKeys.resealedCookies.insert(k) }
    }
    // Just after the server's time when that's later (another Mac's clock ahead of this one's): this Mac's engine keeps a
    // pending value only over an older one, and the server takes the sealed value whatever the times.
    for (field, value) in base.fields where pending.fields[field] == nil {
      pending.fields[field] = LiveSyncState.PendingField(value: value, time: max(at, (base.times[field] ?? 0) + 1))
      pending.resealing = (pending.resealing ?? []).union([field])
    }
    state.pending[k] = pending
  }

  /// A record key (`collection/id`) of a sealed collection.
  nonisolated static func isSealedCollection(_ key: String) -> Bool {
    LiveSyncRecords.sealedFields.keys.contains { key.hasPrefix($0 + "/") }
  }

  /// The service's own mirrors of the state's key records (observed by Settings and the recovery page).
  private func mirrorKeys() {
    let keys = ledger?.state.historyKeys ?? LiveSyncState.HistoryKeys()
    accountKeyID = keys.keyID
    defer { noteEncryption() }
    let saved = keys.keyID != nil && keys.recoveryKeyID == keys.keyID && keys.serverRecoveryWrapped == keys.recoveryWrapped
      && !keys.unsent.contains("recovery")
    recoveryMade = saved ? keys.recoveryMade.map { Date(timeIntervalSince1970: $0 / 1000) } : nil
    let saving = !saved && keys.keyID != nil && keys.recoveryKeyID == keys.keyID && keys.recoveryWrapped != nil
    if recoverySaving != saving { recoverySaving = saving }
    defer { noteConfirmed() }
    // A key set aside here that the account names (a Reset account with a new key that never reached the server: the old
    // key was set aside for it) is this Mac's again.
    if let keyID = keys.keyID, historyKey?.id != keyID, let accountID, let keyStore,
       let aside = try? keyStore.loadAside(account: accountID.uuidString, keyID: keyID) {
      if let historyKey { setAside(historyKey, account: accountID) }
      do {
        try keyStore.save(aside, account: accountID.uuidString)
      } catch {
        FlightJournal.shared.note(.syncError, note: "keychain save")
      }
      historyKey = aside
    }
    // A key kept here that isn't the account's (it started over on another Mac) is set aside, not deleted: if the
    // server named another key by mistake, it isn't lost.
    if let historyKey, let keyID = keys.keyID, historyKey.id != keyID, let accountID {
      setAside(historyKey, account: accountID)
      self.historyKey = nil
    }
  }

  /// A key this Mac kept that the account no longer names, set aside (`SyncKeyStore.setAside`). If that fails it stays
  /// where it is (unused: it isn't the account's), and setting it aside is tried again next launch.
  private func setAside(_ key: SyncKey, account: UUID) {
    do {
      try keyStore?.setAside(key, account: account.uuidString)
    } catch {
      FlightJournal.shared.note(.syncError, note: "keychain set aside")
    }
  }

  private func noteConfirmed() {
    let confirmed = sealsRecords
    if canMakeRecoveryCode != confirmed { canMakeRecoveryCode = confirmed }
    copyKeyToICloudIfDue()
  }

  // MARK: iCloud Keychain's copy

  /// The account's key into iCloud Keychain, written (where missing) or replacing another key's, only once this launch
  /// made it (or sent it again) and the server has it, or this launch's server answers confirmed it (a sync caught up in
  /// the account's epoch, or the server taking a Reset account's new key): a copy that isn't the account's heals.
  /// Never from saved state alone: a relaunched Mac whose account was deleted elsewhere (its copy deleted, the server
  /// refusing it) doesn't write its key back. Done once per key a launch.
  private func copyKeyToICloudIfDue(resetTook: Bool = false) {
    guard sealsRecords || resetTook, let key = historyKey, iCloudCopy != key.id, let accountID, let keyStore,
          keyMadeHere == key.id || keyConfirmedThisLaunch == key.id else { return }
    do {
      let there = try keyStore.loadSynced(account: accountID.uuidString)
      if there?.id == key.id {
        iCloudCopy = key.id
      } else {
        try keyStore.saveSynced(key, account: accountID.uuidString)
        iCloudCopy = key.id
      }
    } catch {
      // Tried again next launch.
      iCloudCopy = key.id
      FlightJournal.shared.note(.syncError, note: "keychain synced copy")
    }
  }

  /// A Mac without the account's key takes iCloud Keychain's copy when it's the key the account names (`keyId`, the
  /// check a recovery code and another Mac's Allow pass): kept as its own, and everything downloaded again, readable. No
  /// card or question; the join's card goes on its own. Read at each sync while the key is missing (a silent read).
  private func takeICloudKeyIfThere() async {
    guard needsHistoryKey, let want = accountKeyID, let accountID, let keyStore,
          let key = try? keyStore.loadSynced(account: accountID.uuidString), key.id == want else { return }
    iCloudCopy = key.id
    keyRequests.stopAsking()
    await adoptKey(key, method: "icloud")
  }


  /// The account's `synckey` rows into the state: which key seals its history, whether the first Mac finished, the
  /// recovery wrap.
  private func noteKeys(_ rows: [LiveRow]) {
    guard let ledger, rows.contains(where: { !$0.deleted }) else { return }
    ledger.mutate { state -> Set<String> in
      for row in rows where !row.deleted {
        switch row.id {
        case "account":
          if let id = row.fields["keyId"]?.string {
            state.historyKeys.keyID = id
            state.historyKeys.serverKeyID = id
            // The new epoch's key: the one kept across the reset is the account's (carry on) or it isn't (set aside, and
            // this Mac asks for the new one: `mirrorKeys`).
            state.historyKeys.kept = nil
          }
          if let made = row.fields["made"]?.number { state.historyKeys.made = made }
          if let migrated = row.fields["migrated"]?.number { state.historyKeys.migrated = migrated }
        case "recovery":
          guard let wrapped = row.fields["wrapped"]?.string, let id = row.fields["keyId"]?.string else { continue }
          state.historyKeys.serverRecoveryWrapped = wrapped
          // A code made here and still on its way stays this Mac's until the server answers it (taken or refused).
          if state.historyKeys.unsent.contains("recovery") { continue }
          state.historyKeys.recoveryWrapped = wrapped
          state.historyKeys.recoveryKeyID = id
          state.historyKeys.recoveryMade = row.fields["made"]?.number
        default: break
        }
      }
      return []
    }
    mirrorKeys()
  }

  /// The key records made here that haven't reached the server, as changes (from the state, so a quit in between
  /// loses none).
  private func keyChanges() -> [(name: String, change: LiveChange)] {
    guard let keys = ledger?.state.historyKeys, !keys.unsent.isEmpty else { return [] }
    var out: [(String, LiveChange)] = []
    if keys.unsent.contains("account"), let id = keys.keyID {
      let at = keys.made ?? nowMS
      out.append(("account", LiveChange(collection: LiveSyncRecords.syncKey, id: "account",
                                        set: ["keyId": [.string(id), .number(at)], "made": [.number(at), .number(at)]], create: true)))
    }
    if keys.unsent.contains("migrated"), let at = keys.migrated {
      // Every change to the account's key record names the key.
      out.append(("migrated", LiveChange(collection: LiveSyncRecords.syncKey, id: "account",
                                         set: ["keyId": [.string(keys.keyID ?? ""), .number(keys.made ?? at)], "migrated": [.number(at), .number(at)]])))
    }
    if keys.unsent.contains("recovery"), let wrapped = keys.recoveryWrapped, let id = keys.recoveryKeyID, let at = keys.recoveryMade,
       id == keys.keyID, keys.serverKeyID == id {
      out.append(("recovery", LiveChange(collection: LiveSyncRecords.syncKey, id: "recovery",
                                         set: ["wrapped": [.string(wrapped), .number(at)], "keyId": [.string(id), .number(at)],
                                               "made": [.number(at), .number(at)]], create: true)))
    }
    return out
  }

  /// Seals the account's history when it's due: the first Mac with `sealsHistory` makes the key once the join is done
  /// (not while it waits for another Mac's Reset account, whose Mac may be making one), and sends its visits again,
  /// sealed; once they're all up, `migrated` lets the server drop the readable ones. True: something to push.
  private func sealHistoryIfDue() async -> Bool {
    guard let ledger, !ledger.state.joining, let accountID else { return false }
    let keys = ledger.state.historyKeys
    // A key kept here for this epoch but never published (quit between the Keychain and the state): published now.
    let unpublished = keys.keyID == nil && historyKey != nil && keys.making == historyKey?.id
    // The account's key kept across this Mac's own Reset account (`resettingAccount`): sent again, not a new one.
    let republish = keys.keyID == nil && historyKey != nil && keys.kept == historyKey?.id && keys.wantsKey
    // Any other key kept here while the account has none (a delete that failed at a reset or a lost race): set aside,
    // so it doesn't stop this Mac making the account's. Not one kept across another Mac's Reset account: it waits for
    // the new epoch's key record.
    if makesKey, keys.keyID == nil, !unpublished, !republish, let leftover = historyKey, keys.kept != leftover.id,
       ledger.state.afterReset == nil, !ledger.state.resetHere {
      setAside(leftover, account: accountID)
      historyKey = nil
    }
    // Not while this Mac's own Reset account is on its way (`resetHere`, until the new epoch is seen): a key made in the
    // old epoch would go with it.
    // In a sealed account's epoch that waits for its key (after another Mac's Reset account), only the Mac that reset
    // makes it (`wantsKey`): the switch alone doesn't, so no other Mac's key gets in first.
    let mayMake = makesKey && (keys.wantsKey || !keys.serverSealed)
    if mayMake || unpublished || republish, keys.keyID == nil, historyKey == nil || unpublished || republish,
       ledger.state.afterReset == nil, !ledger.state.resetHere, let keyStore {
      let key: SyncKey
      if unpublished || republish, let historyKey {
        key = historyKey
      } else {
        key = SyncKey.random(account: accountID.uuidString)
        ledger.mutate { state -> Set<String> in
          state.historyKeys.making = key.id
          return []
        }
        writeState()
        do {
          try keyStore.save(key, account: accountID.uuidString)
        } catch {
          FlightJournal.shared.note(.syncError, note: "keychain save")
          return false
        }
      }
      keyMadeHere = key.id
      historyKey = key
      let at = nowMS
      ledger.mutate { state -> Set<String> in
        state.historyKeys.making = nil
        state.historyKeys.wantsKey = false
        state.historyKeys.kept = nil
        state.historyKeys.keyID = key.id
        state.historyKeys.made = at
        state.historyKeys.unsent.insert("account")
        // The same key: its recovery wrap goes again too (once the server takes the key), so the code still opens it.
        if republish, state.historyKeys.recoveryKeyID == key.id, state.historyKeys.recoveryWrapped != nil {
          state.historyKeys.unsent.insert("recovery")
        }
        // Every record of a sealed collection the server has goes up again, sealed, before `migrated` scrubs the
        // readable ones: once the server confirms the key (`resealDue`), from the base as it is then. Visits through
        // `markAllUnsynced`.
        state.historyKeys.resealDue = true
        return []
      }
      mirrorKeys()
      writeState()
      // Every visit goes up again, sealed, before `migrated` lets the server drop the readable ones.
      try? await history?.markAllUnsynced()
      visitsPending = true
      return true
    }
    // The key confirmed: every record of a sealed collection the server has, as it is now, is marked to go up sealed.
    if keys.resealDue, sealsRecords {
      ledger.mutate { state -> Set<String> in
        state.historyKeys.resealDue = false
        for (k, base) in state.base where Self.isSealedCollection(k) && !base.isDeleted { state.historyKeys.cameReadable.insert(k) }
        return []
      }
    }
    // What came readable goes up sealed first.
    if !ledger.state.historyKeys.cameReadable.isEmpty, sealsRecords {
      let at = nowMS
      // A record not in the model yet is resealed too: its pending copy holds the server's values, which the model still
      // takes when it applies (`LiveSyncEngine.unappliedPlan`).
      let resealed = ledger.mutate { state -> (keys: Set<String>, result: Set<String>) in
        var resealed = Set<String>()
        for k in state.historyKeys.cameReadable {
          guard let base = state.base[k], !base.isDeleted else { continue }
          Self.reseal(k, base: base, at: at, state: &state)
          resealed.insert(k)
        }
        state.historyKeys.cameReadable = []
        return (resealed, resealed)
      }
      if !resealed.isEmpty { return true }
    }
    // With Cookies off, a cookie set this Mac holds for the switch (its own change, made while it was on) doesn't keep
    // `migrated` back: it goes up sealed once Cookies is on again, and the server's readable copy of that site's set, if
    // it has one, goes with the scrub. The migration's reseals go up with Cookies off too (`resealsOnly`).
    let state = ledger.state
    let sealedPending = state.pending.keys.contains {
      Self.isSealedCollection($0) && (syncsCookies || !$0.hasPrefix(LiveSyncRecords.cookies + "/") || LiveSyncEngine.resealsOnly($0, state))
    }
    if let historyKey, keys.keyID == historyKey.id, keys.migrated == nil, !visitsPending, !sealedPending, ledger.state.historyKeys.cameReadable.isEmpty,
       !ledger.state.historyKeys.resealDue,
       !keys.unsent.contains("account") {
      let at = nowMS
      ledger.mutate { state -> Set<String> in
        state.historyKeys.migrated = at
        state.historyKeys.unsent.insert("migrated")
        return []
      }
      // How long this Mac took to seal what it had, from making the key.
      if keyMadeHere == historyKey.id, let made = keys.made {
        Analytics.capture(.encryptionFinished(seconds: max(0, Int((at - made) / 1000))))
      }
      writeState()
      return true
    }
    return false
  }

  /// Keeps `code` as the account's recovery code: the key wrapped with it goes up, and an earlier code stops working
  /// (its wrap is replaced). False: no key here to wrap, or the server hasn't confirmed it yet. Saved once
  /// `recoveryMade` is set (the server answered with this wrap).
  @discardableResult
  public func keepRecoveryCode(_ code: RecoveryCode) async -> Bool {
    guard let ledger, let historyKey, let accountID, canMakeRecoveryCode else { return false }
    let wrapped = code.wrap(historyKey, account: accountID.uuidString)
    let at = nowMS
    ledger.mutate { state -> Set<String> in
      state.historyKeys.recoveryWrapped = wrapped
      state.historyKeys.recoveryKeyID = historyKey.id
      state.historyKeys.recoveryMade = at
      state.historyKeys.unsent.insert("recovery")
      return []
    }
    mirrorKeys()
    writeState()
    await syncNow()
    return true
  }

  public enum RecoveryOutcome: Equatable, Sendable {
    /// The key is here: the account's history comes down readable.
    case done
    /// Not this account's code (or mistyped).
    case wrongCode
    /// The account has no recovery code for its key (or it hasn't come down yet).
    case noCode
  }

  /// A recovery code typed on a Mac without the key: the key unwrapped, kept, and the account's sealed history
  /// downloaded again, now readable; this Mac's own visits go up sealed.
  public func useRecoveryCode(_ typed: String) async -> RecoveryOutcome {
    guard let ledger, let accountID, let keyID = ledger.state.historyKeys.keyID, let wrapped = ledger.state.historyKeys.recoveryWrapped,
          ledger.state.historyKeys.recoveryKeyID == keyID else { return .noCode }
    guard let code = RecoveryCode(typed), let key = code.unwrap(wrapped, keyID: keyID, account: accountID.uuidString) else {
      return .wrongCode
    }
    keyRequests.stopAsking()
    await adoptKey(key, method: "code")
    await syncNow()
    return .done
  }

  /// The account's key, come to a Mac without it (a recovery code, or another Mac's Allow): kept, the account's sealed
  /// records downloaded again, now readable, and this Mac's own visits sent up sealed.
  /// `method`: how it came, for `sync_key_joined` (icloud, allow or code).
  private func adoptKey(_ key: SyncKey, method: String) async {
    guard let accountID, let ledger else { return }
    Analytics.capture(.syncKeyJoined(method: method))
    // Everything is downloaded again with it (a join waiting for it starts over): noted, and written, before the key is
    // kept, so a quit in between still downloads the rows that went by unopened.
    ledger.mutate { state -> Set<String> in
      state.historyKeys.repullDue = true
      return []
    }
    saveNow()
    do {
      try keyStore?.save(key, account: accountID.uuidString)
    } catch {
      // Kept for this launch; the code (or another Allow) is needed again after a relaunch.
      FlightJournal.shared.note(.syncError, note: "keychain save")
    }
    historyKey = key
    runAgain = true
    visitsPending = true
    try? await history?.markAllUnsynced()
  }

  // MARK: Approving another device

  /// Ask again: a new request for the account's key (after Don't allow, or nobody answered).
  public func askAgainForKey() async {
    guard needsHistoryKey else { return }
    keyRequests.startAsking()
    await syncNow()
  }

  /// Show numbers, on the card: this Mac answers another device's request, so both can show the digits. The person's
  /// (the app refuses agents before calling this); at most 5 an hour (`LiveKeyRequests.showNumbers`).
  public func showKeyRequestNumbers(_ id: String) async {
    guard sealsRecords, keyRequests.showNumbers(id) else { return }
    await syncNow()
  }

  /// Allow, on the card: the account's key goes to the asking device, sealed to it. Only the person's (the app refuses
  /// agents before calling this).
  public func allowKeyRequest(_ id: String) async {
    guard sealsRecords, let historyKey, let accountID else { return }
    guard keyRequests.allow(id, key: historyKey, account: accountID.uuidString) else { return }
    await syncNow()
  }

  /// Don't allow.
  public func refuseKeyRequest(_ id: String) async {
    keyRequests.refuse(id)
    await syncNow()
  }

  /// What Reset account does with the key, as its dialog shows it (one condition for both): nil, a readable
  /// account (no key kept or made); true, it keeps this Mac's key, the account's and confirmed by the server; false, it
  /// makes a new one. A sealed account's new epoch that no Mac has sent its key to yet is sealed too (`serverSealed`):
  /// this Mac has no key of it to keep, so the reset makes one rather than leave the account keyless.
  public var resetKeepsKey: Bool? {
    guard accountKeyID != nil || ledger?.state.historyKeys.serverSealed == true else { return nil }
    return sealsRecords
  }

  /// Reset account (Settings, the command bar, the recovery code page): the synced data is deleted (a new epoch) and
  /// every Mac joins again. A sealed account keeps its key unless `newKey` or this Mac has none (`resettingAccount`).
  /// Whatever a Mac still has goes up again.
  ///
  /// A sealed account's reset names the new epoch's key, which the server writes with it, so the account never waits for
  /// this Mac to send it (it may quit, or turn sync off, first): a plain one the key it keeps; one with a new key (`newKey`,
  /// or a Mac without the account's) a key made here first. Its recovery code is made afterwards, as for any key. The old
  /// key is set aside meanwhile. If the reset fails here, the old key is this Mac's again and the new one is set aside in
  /// turn: a lost answer can follow a reset the server applied, and the key the account names next is the one kept
  /// (`mirrorKeys`).
  public func resetAccount(newKey: Bool) async throws {
    guard let token = account.token else { throw DewAPIError.notSignedIn }
    let keeps = resetKeepsKey == true && !newKey ? historyKey?.id : nil
    var naming = keeps.map { DewAPIClient.ResetKey.keep(keyID: $0) }
    var made: SyncKey?
    let previous = historyKey
    if resetKeepsKey != nil, keeps == nil, let accountID, let keyStore {
      let key = SyncKey.random(account: accountID.uuidString)
      // Kept before the reset goes: a quit while it's on its way leaves this Mac with the key the server may have taken.
      if let previous { try keyStore.setAside(previous, account: accountID.uuidString) }
      do {
        try keyStore.save(key, account: accountID.uuidString)
      } catch {
        if let previous { try? keyStore.save(previous, account: accountID.uuidString) }
        throw error
      }
      historyKey = key
      keyMadeHere = key.id
      made = key
      naming = .new(keyID: key.id, made: nowMS)
    }
    resettingAccount(newKey: newKey, made: made)
    do {
      try await api.clearSync(sealing: true, key: naming, token: token)
    } catch {
      // No answer that the reset happened, which isn't an answer that it didn't: a timeout, a dropped connection or an
      // error from in front of the server can follow a reset the server applied, naming the new key. The old key is this
      // Mac's again, and the new one is set aside, so whichever key the account names next is this Mac's (`mirrorKeys`).
      if let made, let accountID {
        // Before the old key goes back: setting a key aside also drops it as the account's.
        try? keyStore?.setAside(made, account: accountID.uuidString)
        if let previous { try? keyStore?.save(previous, account: accountID.uuidString) } else { keyStore?.delete(account: accountID.uuidString) }
        historyKey = previous
        keyMadeHere = nil
        ledger?.mutate { state -> Set<String> in
          state.historyKeys.making = nil
          return []
        }
      }
      resettingAccount(done: false)
      throw error
    }
    // The server took the new key with the reset: iCloud Keychain's copy goes now, not at this Mac's next sync, so the
    // other Macs on the Apple Account get in even if this one never syncs again.
    if let made {
      keyConfirmedThisLaunch = made.id
      copyKeyToICloudIfDue(resetTook: true)
    }
  }

  // MARK: Cookies

  /// The cookies are read every `cookieInterval` (and at quit, `checkCookies`): what changed is pending.
  private func startCookieChecks() {
    cookieTask?.cancel()
    cookieTask = nil
    guard cookies != nil, sync?.autoSync.contains(.cookies) == true else { return }
    let interval = cookieInterval
    cookieTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.checkCookies()
        do { try await Task.sleep(for: interval) } catch { return }
      }
    }
  }

  /// The person cleared a profile's website data on purpose (Preferences › Websites › Clear data: `sites`, or every
  /// site when nil), after the engine did: the sites it emptied go up marked `cleared`, so the server takes them even
  /// when they're many (`live.ts` `cookieWipe` refuses 5 or more unmarked empty sets as a wipe). Only this act marks: an
  /// empty set the cookie check finds on its own (a site's sign-out, or the engine losing them) never is. Checks the
  /// cookies at once when enabled. With only Cookies off, the intention waits in memory until checks resume.
  public func websiteDataCleared(profile: BrowserProfile, sites: [String]?) {
    guard isActive, let ledger else { return }
    let prefix = LiveSyncRecords.cookies + "/" + LiveCookies.profileKey(profile) + "/"
    // Engine site keys can be narrower than the legacy sync groups. Only mark a matching group as deliberately cleared.
    let keys = sites.map { $0.filter { WebsiteDataCatalog.site(ofCookieDomain: $0) == $0 }.map { prefix + $0 } }
      ?? ledger.state.base.keys.filter { $0.hasPrefix(prefix) }
    guard !keys.isEmpty else { return }
    clears += 1
    for k in keys { clearedHere[k] = clears }
    if syncsCookies { Task { [weak self] in await self?.checkCookies() } }
  }

  /// Reads the cookies and notes how they differ from the server's.
  public func checkCookies() async {
    guard isActive, syncsCookies, let cookies, let ledger else { return }
    let seen = ledger.state.base
    let version = cookiePreferenceVersion
    // Clears made before this read began: what it finds of their sites is after them.
    let clearedBefore = clears
    let records = await cookies.records(profiles: library.profiles)
    // The person cleared website data during this read: it may be from before the clear, and would take back the empty
    // sets the clear's own check notes (that check, which follows every clear, reads it whole).
    guard isActive, syncsCookies, self.ledger === ledger, cookiePreferenceVersion == version, clears == clearedBefore else { return }
    // A site the server has cookies for and this Mac has none: an empty set.
    var local: [LiveRecordKey: LiveFields?] = records.mapValues { .some($0) }
    for k in ledger.state.base.keys where k.hasPrefix(LiveSyncRecords.cookies + "/") {
      if let key = LiveRecordKey(string: k), local[key] == nil { local[key] = .some(LiveCookies.emptySet) }
    }
    // A site whose set changed while the cookies were read (another Mac's, applied meanwhile): read again next time.
    local = local.filter { key, _ in seen[key.string]?.times[LiveCookies.field] == ledger.state.base[key.string]?.times[LiveCookies.field] }
    ledger.mutate { LiveSyncEngine.diff(local, state: &$0, now: nowMS) }
    // The sets the server deleted that this Mac still has as they were go up again so.
    if !ledger.state.cookiesLost.isEmpty { ledger.mutate { LiveSyncEngine.restoreLostCookies(local, state: &$0) } }
    markCleared(read: Set(local.keys.map(\.string)), before: clearedBefore)
    if ledger.state.hasPending { schedulePush(urgent: false) }
    writeState()
  }

  /// After a cookie check that read the sites cleared before it (`clearedHere`, number up to `before`): each one it found
  /// empty is marked `cleared`, and each is done with (found with cookies again, it's no longer the clear's). A site the
  /// check left out (`read`: another Mac's set applied meanwhile) keeps its mark for the next one.
  private func markCleared(read: Set<String>, before: Int) {
    guard let ledger, !clearedHere.isEmpty else { return }
    let done = clearedHere.filter { $0.value <= before && (read.contains($0.key) || ledger.state.base[$0.key] == nil) }.map(\.key)
    guard !done.isEmpty else { return }
    for k in done { clearedHere[k] = nil }
    ledger.mutate { state -> Set<String> in
      var marked = Set<String>()
      for k in done {
        guard var pending = state.pending[k], LiveSyncEngine.isEmptyCookieSet(pending), pending.cleared != true else { continue }
        pending.cleared = true
        state.pending[k] = pending
        marked.insert(k)
      }
      return marked
    }
  }

  /// The doorbell rang: an account on a newer format stops sync without a pull; otherwise new rows or another epoch
  /// bring a sync.
  func heard(_ ring: ConvexDoorbell.Ring) {
    guard isActive else { return }
    if ring.format > LiveSyncFormat.current { return stopForUpdate(LiveUpdateRequired()) }
    // The account is on a format this Mac reads and doesn't write yet: it writes it now, and syncs so what it has under
    // the names before moves.
    if ring.format > wire {
      useFormat(ring.format)
      Task { await syncNow() }
      return
    }
    if ring.epoch != state.epoch || ring.seq > state.cursor { Task { await syncNow() } }
  }

  /// While sync is paused for an update, Settings › Account keeps saying why (a round's success or a new activation
  /// clears errors).
  private func keepPauseReason() {
    guard updateRequired else { return }
    lastError = LiveUpdateRequired().errorDescription
    sync?.noteFailure(lastError)
  }

  /// E2E only: as after an update and a new launch, sync may run again (the account's format is checked anew).
  public func forgetUpdateRequiredForTests() {
    pausedAccount = nil
    lastError = nil
  }

  /// Sync stops for an update, once per launch: what's pending stays in the ledger, and goes up after Dew is updated.
  private func stopForUpdate(_ error: LiveUpdateRequired) {
    guard !updateRequired, let accountID else { return }
    pausedAccount = accountID
    FlightJournal.shared.note(.syncError, note: "updateRequired")
    lastError = error.errorDescription
    sync?.noteFailure(lastError)
    onUpdateRequired?()
  }

  // MARK: Doorbell and polling

  private func ringable(_ info: DewAPIClient.LivePage.Doorbell?, token: String) {
    guard usesDoorbell, doorbell == nil, let info else { return }
    let bell = ConvexDoorbell(deployment: info.url, query: info.query, token: token)
    bell.onRing = { [weak self] ring in self?.heard(ring) }
    bell.onRefused = { [weak self] in
      guard let self else { return }
      self.doorbell = nil
      Task { await self.account.checkIn() }
    }
    bell.onConnectedChange = { [weak self] connected in self?.isDoorbellConnected = connected }
    doorbell = bell
    bell.start()
  }

  /// Without the doorbell, or with changes that couldn't go up (offline), sync every `pollInterval`. A Mac waiting for
  /// the account's key also looks in iCloud Keychain then (a read on this Mac, no request): its copy can come at any
  /// time, and nothing rings for it. Found, a sync takes everything in, readable.
  var pollNeeded: Bool { !isDoorbellConnected || hasSendableChanges || lastError != nil || needsHistoryKey }

  /// The poll rests (looks every `restingPollInterval`): the doorbell brings the other Macs' changes and nothing here
  /// waits. Each look picks the next wait, and a change to what it depends on picks again (`repickPoll`).
  @ObservationIgnored private(set) var pollRests = false
  /// The poll is waiting for its next look (not in the middle of one: a sync or a keychain read is never cut off).
  @ObservationIgnored private var pollSleeps = false

  private func startPolling() {
    pollTask?.cancel()
    pollRests = !pollNeeded
    pollSleeps = true
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let interval = self?.nextPoll() else { return }
        self?.pollSleeps = true
        do { try await Task.sleep(for: interval) } catch { return }
        guard let self, self.isActive else { return }
        self.pollSleeps = false
        let waited = self.needsHistoryKey
        if waited, !self.running { await self.takeICloudKeyIfThere() }
        if !self.isDoorbellConnected || self.hasSendableChanges || self.lastError != nil || (waited && !self.needsHistoryKey) {
          await self.syncNow()
        }
      }
    }
  }

  private func nextPoll() -> Duration {
    pollRests = !pollNeeded
    return pollRests ? restingPollInterval : pollInterval
  }

  /// What the poll's wait depends on changed (`pollNeeded`): a sleeping poll whose wait is now the other one starts again
  /// with it. A reason to poll wakes a resting poll at once; one that's over lets it rest from now. In the middle of a
  /// look, it picks by itself after.
  private func repickPoll() {
    guard isActive, pollTask != nil, pollSleeps, pollRests == pollNeeded else { return }
    startPolling()
  }
}

extension LiveApplyPlan {
  /// The plan's records of `collection`.
  func only(_ collection: String) -> LiveApplyPlan {
    LiveApplyPlan(upserts: upserts.filter { $0.key.collection == collection }, deletes: deletes.filter { $0.collection == collection })
  }

  mutating func drop(_ collections: Set<String>) {
    upserts = upserts.filter { !collections.contains($0.key.collection) }
    deletes = deletes.filter { !collections.contains($0.collection) }
  }
}
