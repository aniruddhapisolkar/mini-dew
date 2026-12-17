import AppKit
import DewCore
import Observation
import UserNotifications

/// What an agent needs from the person while they can't see where it asks: a card at the top right saying the agent
/// doing a task needs them, with the choice of going to it or answering there. One list for the app: a running job's
/// unseen page's question, held for the person instead of turned down, and the asks of chats that aren't on screen (an
/// outside agent's Dew ask and its own prompt, Dew Agent's question, `dew ask-human`). The cards show at the top right of
/// one window (`NeedsYouCornerView`); while one can, no macOS notification goes up for them.
@MainActor
@Observable
final class NeedsYou {
  /// A window the cards can show in: a browser window, or a mini-window (by its page).
  enum Host: Hashable {
    case window(ObjectIdentifier)
    case miniWindow(UUID)
  }

  enum Kind: String, Sendable {
    /// A running job's unseen page's question, held (`held`).
    case heldPage
    /// An outside agent's Dew ask in its chat in Agents.
    case agentAsk
    /// An outside agent's own prompt ("Approve this in Claude Code?").
    case prompt
    /// Dew Agent's question in a chat (a card that needs a reply).
    case chatAsk
    /// A Dew Agent run Dew restarted during a step that may have gone through:
    /// checked in its chat ("I checked. Carry on"), so Go to it only.
    case heldStep
    /// `dew ask-human` on a page.
    case askHuman
    /// Another Mac's agent's `dew ask-human` in its synced chat (Done and Skip, no field).
    case remoteAsk
    /// A T3 Code thread waiting for the person, in a Dew Agent chat that watches it: answered in T3 Code, so
    /// Open T3 only.
    case t3Box
    /// A site's question asked while its page showed nowhere (`PageCards.unseenQuestions`): the page named, what it asks,
    /// and Go to it only; its own card over the page answers it.
    case waitingPage
    /// Another device asking for the account's key:
    /// Show numbers, the digits and Allow, answered on its card only.
    case keyRequest
    /// This Mac asking the account's other devices for its key: the digits to compare, how the request ended, Ask again
    /// and Other ways (the recovery code page, which says the same: the card goes while it shows).
    case keyAsk
    /// An extension that turned the browser's own password saving off, asked about once as the default password manager
    /// (`PasswordDefaultAsk`): Not now and Use <name>, answered on its card only.
    case passwordDefault
    /// The default password manager's Mac app must allow Dew (`PasswordAppCard`: Enpass): Get <name> when the app isn't
    /// here, Open <name> and allow Dew when it is; Done or Not now ends it. Answered on its card only.
    case passwordApp
  }

  /// One card.
  struct Entry: Identifiable, Equatable {
    let id: String
    let kind: Kind
    /// When it first came up (newest on top); a held ask keeps its own across moves.
    let created: Date
    /// Who needs the person ("Dew Agent", "Claude Code").
    var agent: String
    /// The task or chat it's for, when known.
    var task: String?
    /// What it needs ("kayak.com wants your location").
    var need: String
    /// The asking page's site, for its icon (a page's question).
    var site: URL?
    var tabID: UUID?
    var thread: UUID?
    /// An outside agent's Dew ask (`AgentAsk.id`), drawn with its own controls.
    var ask: UUID?
    /// A held page question (its `ModalPresenter.Modal.id` in `held`).
    var modalID: String?
    /// The exact ask its answers name: Dew Agent's card's request, a `dew ask-human` question's id, an outside
    /// prompt's id. An answer goes only while that one is still the one asking.
    var request: UUID?
    /// Dew Agent's question while its chat is closed (`AgentPresence.Question.isNotice`): answered in its chat, so Go to it only.
    var notice = false
    /// `dew ask-human --reply`: answered in words where it asks, so its card has Go to it only.
    var allowsReply = false
    /// A T3 Code thread's box (`t3Box`): its name is the task, "Waiting for you in T3 Code" the need.
    var t3Box: SourceValue?
    /// Its own title in place of "<agent> needs you" (another device's key request says what it wants).
    var heading: String?

    var title: String { heading ?? "\(agent) needs you" }
    var line: String {
      guard let task, !task.isEmpty else { return needLine }
      return need.isEmpty ? task : "\(task): \(need)"
    }

    /// What it needs, as a sentence ("Kayak.com wants your location").
    var needLine: String { need.prefix(1).uppercased() + need.dropFirst() }

    /// A site's or an agent's permission (a held page question, an outside agent's Dew ask, another Mac's ask): its card shows the task on a
    /// line of its own, cut alone, and what it needs whole under it as it's written (a host stays lowercase), so a long task title never hides who asks or for what
    /// while Allow shows.
    var keepsNeedWhole: Bool {
      (kind == .heldPage || kind == .agentAsk || kind == .remoteAsk || kind == .heldStep) && !(task ?? "").isEmpty && !need.isEmpty
    }
  }

  /// A value from an ask's own source that a card is drawn from (a T3 Code thread's box), compared as itself, so a
  /// change in it draws the card again.
  struct SourceValue: Equatable {
    let value: Any
    private let same: (Any) -> Bool

    init<T: Equatable>(_ value: T) {
      self.value = value
      same = { ($0 as? T) == value }
    }

    static func == (a: Self, b: Self) -> Bool { a.same(b.value) }
  }

  /// A chat ask's own answers: whether its answer surface is on screen (then its card goes), and Go to it.
  struct Reach {
    var isOnScreen: @MainActor () -> Bool
    var goTo: @MainActor () -> Void
  }

  /// A held page question's facts, kept while it moves between `held` and a window's questions.
  final class Held {
    let modalID: String
    let tabID: UUID
    let jobID: UUID
    /// Its page's document when it asked: a click after the page moved on answers nothing.
    let document: Int
    let created: Date
    let site: String
    /// What it asked, for the worker and the card ("asked for your location").
    let asked: String
    /// What it wants ("your location").
    let wants: String
    var task: String?
    /// Settled by Dew (navigation, close, Stop, the job ending, `dew dialog dismiss`): the worker isn't told an answer.
    var automatic = false
    var notification: String?
    /// Whether its notification was weighed: once per ask, when it's held and no card can show it.
    var weighed = false

    init(modalID: String, tabID: UUID, jobID: UUID, document: Int, site: String, wants: String, task: String?) {
      self.modalID = modalID
      self.tabID = tabID
      self.jobID = jobID
      self.document = document
      self.created = Date()
      self.site = site
      self.wants = wants
      self.asked = wants.hasPrefix("your") ? "asked for \(wants)" : "asked \(wants)"
      self.task = task
    }
  }

  @ObservationIgnored weak var services: AppServices?

  /// The held page questions: no window draws this presenter; each moves into its page's window when that page comes
  /// on screen (`reveal`), and back when it leaves before an answer (`holdQuestions(of:from:)`).
  let held = ModalPresenter()
  @ObservationIgnored private var heldInfo: [String: Held] = [:]

  /// When each chat ask was first seen (newest on top; a card keeps its place while its ask lives).
  @ObservationIgnored private var firstSeen: [String: Date] = [:]
  /// Cards the person closed with ✕: hidden until their ask settles; the ask, its chat card and ✋ stay.
  private(set) var closedByPerson: Set<String> = []

  /// The window showing the cards now; nil while Dew isn't active, or no window can.
  private(set) var host: Host?
  /// Moves whenever what's on screen may have changed (a window minimized, a Space, Dew hidden): the cards read it, so
  /// they're worked out again.
  private(set) var revision = 0

  /// Why a card's answer didn't go (`AgentPresence.answerProblem`, another Mac's sync off), shown in it.
  var problems: [String: String] = [:]

  /// The windows' corner layers (`NeedsYouCornerLayer`): a control in one holding the keyboard is a card's.
  @ObservationIgnored let cornerLayers = NSHashTable<NSView>.weakObjects()

  /// Each window's card frames, in its window's top-left coordinates (`dew ui` input landing there is refused).
  @ObservationIgnored var cardFrames: [Host: [CGRect]] = [:]

  /// Cards from outside the app's own asks: only the look renderer's stand-ins (E2E, the `needs-you-look` suite), set by
  /// `Testing` and cleared after it. Nil in use: no stand-in lives here.
  var testingSource: (any NeedsYouCardSource)?

  /// The notification decisions made (E2E: "card, no notification"), newest last: the ask and whether one went up.
  @ObservationIgnored private(set) var gateLog: [(id: String, posts: Bool)] = []

  /// When each card last came up or moved (its place in its column, its window): its answers wait the double-click
  /// interval after (as Chromium's bubbles), so a click meant for what was there doesn't answer it.
  @ObservationIgnored private var placedAt: [String: Date] = [:]
  /// `dew dialog ask`s waiting on a question that goes back to the list (`moveToHeld`): each ends at once, unanswered.
  @ObservationIgnored private var heldWaiters: [String: @MainActor () -> Void] = [:]
  /// What `revision` last stood for: the host and the cards it shows.
  @ObservationIgnored private var shownSignature: [String] = []

  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  /// The chats' asks being watched (`watchAsks`): a new one mounts its window's corner layer and picks the host.
  @ObservationIgnored private var watchingAsks = false
  @ObservationIgnored private var refreshQueued = false

  // MARK: Setting up

  func start(services: AppServices) {
    self.services = services
    guard observers.isEmpty else { return }
    refreshSoon()
    watchKeyRequests()
    let center = NotificationCenter.default
    let names: [Notification.Name] = [
      NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification,
      NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
      NSApplication.didHideNotification, NSApplication.didUnhideNotification,
    ]
    for name in names {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.refreshSoon() }
      })
    }
    observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                                                       queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshSoon() }
    })
  }

  // MARK: Which window

  /// The key browser window (a main window or a mini-window), else the frontmost on-screen main window, while Dew is
  /// active (`PanelKeyboard.appIsActive`: a background test run counts as in front); never one showing the sign-in card
  /// or setup. A window's own sheet or panel being key counts as that window (`KeyboardOwner`): the list a card's ⌄
  /// opens takes the keyboard, and the card stays where it is, its list open.
  func pickHost() -> Host? {
    guard NSApp != nil, PanelKeyboard.appIsActive, !NSApp.isHidden, let services, let windows = services.windows else { return nil }
    func eligible(_ app: AppState) -> Bool {
      !app.isClosed && !app.requiresSignIn && app.onboarding == nil && Self.isOnScreen(app, in: windows)
    }
    func main(of window: NSWindow) -> AppState? { windows.open.first { windows.controller(of: $0)?.window === window } }
    if let key = NSApp.keyWindow.map(KeyboardOwner.owner(of:)) {
      if let tabID = services.miniWindows.tabID(for: key), Self.isOnScreen(key) { return .miniWindow(tabID) }
      if let app = main(of: key), eligible(app) { return .window(ObjectIdentifier(app)) }
    }
    for window in NSApp.orderedWindows {
      if let app = main(of: window), eligible(app) { return .window(ObjectIdentifier(app)) }
    }
    return nil
  }

  /// Dew Agent's chat's on-screen rule, for any of Dew's windows (a mini-window's included).
  static func isOnScreen(_ window: NSWindow) -> Bool {
    !NSApp.isHidden && window.isVisible && !window.isMiniaturized && (window.isOnActiveSpace || TestLaunch.keepsOwnDesktop)
  }

  /// `isOnScreen` for a browser window.
  static func isOnScreen(_ app: AppState, in windows: BrowserWindows) -> Bool {
    windows.controller(of: app)?.window.map { isOnScreen($0) } ?? false
  }

  func host(of app: AppState) -> Host { .window(ObjectIdentifier(app)) }

  /// The browser window a host is, if it is one.
  func window(of host: Host) -> AppState? {
    guard case .window(let id) = host else { return nil }
    return services?.windows?.open.first { ObjectIdentifier($0) == id }
  }

  /// A card can show now: Dew is active, a window can show it, and nothing there hides the corner (a centered card,
  /// the command layer: it gives way to them). Then no notification goes up for that ask.
  var canShowCards: Bool { pickHost().map { !yields($0) } ?? false }

  /// Something centered is up in `host`, or its sign-in card or setup: the corner gives way, its hit areas included.
  func yields(_ host: Host) -> Bool {
    switch host {
    case .window:
      guard let app = window(of: host) else { return true }
      if app.requiresSignIn || app.onboarding != nil || app.showsWelcomeCard { return true }
      if app.cards.anyShownInWindow { return true }
      if let commands = app.commandSystem, CommandModalLayer.showsContent(commands.env.modals) { return true }
      return false
    case .miniWindow(let tabID):
      guard let miniWindows = services?.miniWindows else { return true }
      if miniWindows.modals(for: tabID)?.current != nil || miniWindows.prompt(for: tabID)?.request != nil { return true }
      return services?.windows?.active?.commandSystem.map { CommandModalLayer.showsContent($0.env.modals, miniWindowTabID: tabID) } ?? false
    }
  }

  /// The gate every needs-you notification goes through: false while a card can show it. Recorded for tests.
  func notifies(_ id: String) -> Bool {
    let posts = !canShowCards
    gateLog.append((id, posts))
    if gateLog.count > 50 { gateLog.removeFirst(gateLog.count - 50) }
    return posts
  }

  // MARK: The cards

  var entries: [Entry] { heldEntries + liveAsks().map(\.entry) }

  private var heldEntries: [Entry] {
    held.all.compactMap { modal in
      guard let info = heldInfo[modal.id] else { return nil }
      return Entry(id: Self.heldEntryID(modal.id), kind: .heldPage, created: info.created, agent: "Dew Agent", task: info.task,
                   need: "\(info.site) wants \(info.wants)", site: (heldTab(info)?.url), tabID: info.tabID, modalID: modal.id)
    }
  }

  static func heldEntryID(_ modalID: String) -> String { "held.\(modalID)" }

  /// An outside agent's prompt's card line after its task: its title names the agent and the card answers it here, so
  /// not its chat's "Approve this in Claude Code?"; the call is in the well below.
  static let promptNeed = "wants to run"

  /// The cards `host` shows, newest first: none in another window, none whose answer surface is on screen, none the
  /// person closed.
  func cards(for host: Host) -> [Entry] {
    _ = revision
    guard host == self.host else { return [] }
    let asks = liveAsks().filter { !$0.reach.isOnScreen() }.map(\.entry)
    return (heldEntries + asks + (testingSource?.cards ?? [])).filter { !closedByPerson.contains($0.id) }.sorted { $0.created > $1.created }
  }

  /// The chats' asks, read from where each lives now, with where each is answered: an outside agent's Dew ask in its
  /// chat and its own prompt, Dew Agent's question in a chat, an agent's question on a page (`dew ask-human`, Dew Agent's
  /// on a page). A card shows while its ask lives and its answer surface isn't on screen.
  private func liveAsks() -> [(entry: Entry, reach: Reach)] {
    guard let services, let windows = services.windows, let app = windows.active ?? windows.open.first else { return [] }
    var asks: [(entry: Entry, reach: Reach)] = []
    func seen(_ id: String) -> Date {
      if let date = firstSeen[id] { return date }
      let now = Date()
      firstSeen[id] = now
      return now
    }
    // The agents' asks: an outside agent's Dew ask and its own prompt, Dew Agent's question and its held step, a T3
    // Code thread, another Mac's ask (`NeedsYouAgentExtras`).
    asks += AppExtras.needsYouAgents?.liveAsks(self, app: app, services: services, seen: seen) ?? []
    // An agent's question on a page (`dew ask-human`, Dew Agent's notice).
    asks += pageAsks(app: app, services: services, seen: seen)
    // A site's question asked while its page showed nowhere, as main's corner
    // card named its page: the page and what it asks. Go to it shows the page, whose own card answers it.
    for (tabID, modal) in PageCards.unseenQuestions() {
      guard let tab = services.library.tab(withID: tabID) else { continue }
      // A private page's is shown only in its own window (one showing its private workspace), as its question stayed
      // there on main: never its title, address or asking site in another window's corner. Elsewhere it just waits on
      // its page's card.
      if tab.isPrivatePage, host.flatMap(window(of:))?.currentWorkspace !== tab.workspace { continue }
      let id = Self.waitingPageID(modal.id)
      // The page as its sidebar row draws it (`drawnRowTitle`: drawn here only, never sent off the Mac).
      asks.append((Entry(id: id, kind: .waitingPage, created: seen(id), agent: tab.drawnRowTitle,
                         need: "\(Self.asker(modal, tab: tab, extensions: services.extensions)) wants \(Self.wants(modal))", site: tab.url, tabID: tabID),
                   Reach(isOnScreen: { false }, goTo: { [weak self] in self?.showPage(tab) })))
    }
    // Another device asking for the account's key, while this Mac has it: its card is the only place it's answered (the
    // sidebar's card went). Its stage is in its words, so a new stage makes the card again.
    if let approval = app.keyRequestShown {
      let id = Self.keyRequestID(approval)
      asks.append((Entry(id: id, kind: .keyRequest, created: seen(id), agent: "Dew", need: KeyRequestCardText.line(approval),
                         heading: KeyRequestCardText.title(approval)),
                   Reach(isOnScreen: { false }, goTo: {})))
    }
    if let extensions = services.extensions, let id = extensions.passwordDefaultAsking, let name = extensions.passwordDefaultAskName {
      typealias Text = ExtensionsSystem.PasswordDefaultAskText
      let entryID = Self.passwordDefaultID(id)
      asks.append((Entry(id: entryID, kind: .passwordDefault, created: seen(entryID), agent: "Dew", need: Text.line(name),
                         heading: Text.title(name)),
                   Reach(isOnScreen: { false }, goTo: {})))
    }
    if let card = services.extensions?.passwordAppCard {
      typealias Text = ExtensionsSystem.PasswordAppCardText
      let entryID = Self.passwordAppID(card)
      asks.append((Entry(id: entryID, kind: .passwordApp, created: seen(entryID), agent: "Dew", need: Text.line(card.name, card.stage),
                         heading: Text.title(card.name, card.stage)),
                   Reach(isOnScreen: { false }, goTo: {})))
    }
    if let ask = app.keyAskShown {
      let id = Self.keyAskID(ask)
      var need = KeyAskText.line(ask)
      if case .waiting(let digits?) = ask { need += " \(SyncJoin.display(digits))" }
      asks.append((Entry(id: id, kind: .keyAsk, created: seen(id), agent: "Dew", need: need, heading: KeyAskText.title),
                   Reach(isOnScreen: { [weak app] in app.map(DewCommands.showsRecoveryCode) ?? true },
                         goTo: { [weak app] in app?.openRecoveryCodePage() })))
    }
    return asks
  }

  /// This Mac's ask's card, by where the ask stands: closed, it comes back with news (the digits, nobody answered, Don't
  /// allow), as it would on a new request. The recovery code page and its Settings row say the same meanwhile.
  static func keyAskID(_ ask: LiveKeyRequests.Ask) -> String {
    switch ask {
    case .none: "keyAsk"
    case .notAsked: "keyAsk.notAsked"
    case .waiting(nil): "keyAsk.waiting"
    case .waiting(let digits?): "keyAsk.digits.\(digits)"
    case .refused: "keyAsk.refused"
    case .unanswered: "keyAsk.unanswered"
    case .limited: "keyAsk.limited"
    case .failed: "keyAsk.failed"
    }
  }

  static func passwordDefaultID(_ extensionID: String) -> String { "passwordDefault.\(extensionID)" }

  /// The card's stage is in its id: the app arriving makes the connect card in place of the get one.
  static func passwordAppID(_ card: PasswordAppCardShown) -> String { "passwordApp.\(card.id).\(card.stage.rawValue)" }

  /// The connect card's main action (Get or Open <name>: the card stays, its step in view) or its Done, Not now or ✕ (it
  /// goes for that manager here): the person's, out of the guard, still the card it was.
  func answerPasswordApp(_ entry: Entry, main: Bool, in host: Host) {
    guard mayAnswer(entry, in: host), let extensions = services?.extensions, let card = extensions.passwordAppCard,
          entry.id == Self.passwordAppID(card) else { return }
    // The card as drawn: the flow checks it's still the one showing before it acts.
    if main { extensions.passwordAppCardMain(card) } else { extensions.passwordAppCardDismiss(card) }
    keysBack(from: host, now: true)
    refreshSoon()
  }

  /// Not now (its ✕ too) or Use on an extension's password-manager card: the person's, out of the guard, still the
  /// extension the card asks about.
  func answerPasswordDefault(_ entry: Entry, use: Bool, in host: Host) {
    guard mayAnswer(entry, in: host), let extensions = services?.extensions, let id = extensions.passwordDefaultAsking,
          entry.id == Self.passwordDefaultID(id) else { return }
    extensions.answerPasswordDefaultAsk(id, use: use)
    keysBack(from: host, now: true)
    refreshSoon()
  }

  // MARK: Another device's request for the account's key

  /// The request the Needs you card shows: another device asking, while this Mac has the key. One that still needs
  /// answering first: an "… is showing the numbers" card never hides another device's request.
  var keyRequestShown: LiveKeyRequests.Approval? {
    LiveKeyRequests.shown(services?.liveSync?.keyRequests.approvals ?? []) { closedByPerson.contains(Self.keyRequestID($0)) }
  }

  /// The key request last noted (`noteKeyRequest`).
  @ObservationIgnored private var lastKeyRequest: LiveKeyRequests.Approval?
  @ObservationIgnored private var keyRequestWatch: StateObservation?

  /// Watched here, for the whole app: with Dew in the background a new request's notification brings the person to its
  /// card, also with no window open (a window's own watch went with it); requests gone take theirs with them.
  private func watchKeyRequests() {
    keyRequestWatch = StateObservation(read: { [weak self] in _ = self?.keyRequestShown }, changed: { [weak self] _ in self?.noteKeyRequest() })
  }

  private func noteKeyRequest() {
    let shown = keyRequestShown
    guard shown != lastKeyRequest else { return }
    lastKeyRequest = shown
    if let shown, shown.stage == .asking {
      KeyRequestNotification.post(shown) { [weak self] in self?.keyRequestShown.map { $0.id == shown.id && $0.stage == .asking } ?? false }
    }
    KeyRequestNotification.remove(except: services?.liveSync?.keyRequests.approvals ?? [])
  }

  /// A key request's card: the asking device and the request's commitment, so a ✕ is for that request only.
  static func keyRequestID(_ approval: LiveKeyRequests.Approval) -> String { "keyRequest.\(approval.id).\(approval.commit.prefix(16))" }

  /// Every key request still open, its card closed or not: a closed one keeps its ✕ until it ends (`keyRequestShown`
  /// skips it, so it isn't among the cards).
  private func openKeyRequestIDs() -> [String] {
    guard let app = services?.windows?.active ?? services?.windows?.open.first else { return [] }
    return (app.liveSync?.keyRequests.approvals ?? []).map(Self.keyRequestID)
  }

  /// The key request `entry` is, while it's still the one this Mac shows (`AppState.keyRequestShown`).
  func keyRequest(_ entry: Entry, app: AppState) -> LiveKeyRequests.Approval? {
    guard entry.kind == .keyRequest, let approval = app.keyRequestShown, Self.keyRequestID(approval) == entry.id else { return nil }
    return approval
  }

  /// Show numbers, Allow or Don't allow on a key request's card: the person's, out of the guard, that request still the
  /// card's (each action refuses agents again, `AppState.showKeyRequestNumbers` and `allowKeyRequest`).
  func answerKeyRequest(_ entry: Entry, in host: Host, app: AppState, _ answer: (AppState, String) -> Void) {
    guard mayAnswer(entry, in: host), let approval = keyRequest(entry, app: app) else { return }
    answer(app, approval.id)
    keysBack(from: host, now: true)
  }

  static func waitingPageID(_ modalID: String) -> String { "waiting.\(modalID)" }

  /// What a site's question asks, after "wants" ("your location", "to open Mail").
  private static func wants(_ modal: ModalPresenter.Modal) -> String {
    if case .externalProtocol(let request) = modal {
      return "to open \(PromptCopy.appName(at: NSWorkspace.shared.urlForApplication(toOpen: request.url)) ?? "another app")"
    }
    return modal.promptWants ?? "to ask you something"
  }

  /// A waiting page question's Go to it: its page in front, where its own card answers it (its mini-window, else a
  /// window's pane, its workspace shown).
  private func showPage(_ tab: BrowserTab) {
    guard let services else { return }
    if let mini = services.miniWindows.window(for: tab.id) {
      if mini.isMiniaturized { mini.deminiaturize(nil) }
      mini.makeKeyAndOrderFront(nil)
    } else {
      services.windows?.showActiveWindow()
      services.actions.goToTab(tab)
      services.windows?.active?.refreshDisplayedTabs()
    }
    NSApp.activate()
    refreshSoon()
  }

  /// The outside agent's Dew ask a card answers in place, while it's still open in its chat.
  func agentAsk(_ entry: Entry) -> AgentAsk? {
    if let ask = testingSource?.ask(for: entry.id) { return ask }
    guard let ask = entry.ask, let thread = entry.thread else { return nil }
    return (NSApp.delegate as? AppDelegate)?.agentPermissions?.openAsk(id: ask, in: thread)
  }

  /// The held page question a card answers, while it's still held.
  func heldModal(_ entry: Entry) -> ModalPresenter.Modal? {
    guard let id = entry.modalID else { return nil }
    return held.all.first { $0.id == id }
  }

  /// A card came up or moved in `host`'s column (`ids`, top first, after `old`): those whose place changed wait the
  /// guard again. Each window's column records only its own cards.
  func placed(_ ids: [String], after old: [String], in host: Host) {
    cornerShownByHost[host] = ids
    let now = Date()
    for id in NeedsYouPlacement.moved(from: old, to: ids) { placedAt[id] = now }
    placedAt = placedAt.filter { ids.contains($0.key) || now.timeIntervalSince($0.value) < 5 }
  }

  /// A card moved in place without changing its place in the column (`NeedsYouPlacement.shifted`): it waits the guard
  /// again (a resize slides the answers sideways under the pointer).
  func shifted(_ id: String) { placedAt[id] = Date() }

  /// The cards each window's corner shows now, top first (`placed`): one behind "+N more" isn't among them.
  private var cornerShownByHost: [Host: [String]] = [:]

  /// The cards `host`'s corner shows now, top first.
  func cornerShown(in host: Host) -> [String] { cornerShownByHost[host] ?? [] }

  /// In the guard after its card came up or moved: a press answers nothing.
  func inGuard(_ id: String) -> Bool {
    placedAt[id].map { Date().timeIntervalSince($0) < NSEvent.doubleClickInterval } ?? false
  }

  /// A press on `entry`'s card in `host` may answer now: out of its guard, the same ask still shown there and,
  /// for a held question, still held for the same page document of the same running job. Re-checked by id when the
  /// click is handled, so one queued while the ask moved (into a window, another card on top) answers nothing.
  func answerable(_ entry: Entry, in host: Host) -> Bool {
    guard !inGuard(entry.id), cards(for: host).contains(where: { $0.id == entry.id }) else { return false }
    guard let modalID = entry.modalID else { return true }
    guard heldModal(entry) != nil, let info = heldInfo[modalID], info.tabID == entry.tabID, let tab = heldTab(info),
          tab.liveState.documentGeneration == info.document,
          let services, AppExtras.needsYouAgents?.runningJobID(of: tab, services: services) == info.jobID else { return false }
    return true
  }

  /// What another agent's input hears when it presses a card's answer (as on a page's question, `AgentPresence`).
  static let onlyYouAnswer = "Only you can answer this."

  /// ✕ on a chat ask's card: hidden until it settles; nothing is answered.
  func closeCard(_ id: String) {
    if AgentInput.refuse(Self.onlyYouAnswer) { return }
    closedByPerson.insert(id)
  }

  /// Go to it on a card: where that ask is answered. A held question's: its page beside its chat, or its window back.
  func goTo(_ entry: Entry) {
    if AgentInput.refuse(Self.onlyYouAnswer) { return }
    if let modalID = entry.modalID { return goToHeld(modalID) }
    liveAsks().first { $0.entry.id == entry.id }?.reach.goTo()
    refreshSoon()
  }

  // MARK: Answering in a card

  static func remoteAskID(_ request: UUID) -> String { "remoteAsk.\(request.uuidString)" }

  /// A press on one of `entry`'s answers in `host` may go now: the person's (another agent's is refused), out of
  /// the guard, and its exact ask still this card's there. The source's own call checks its request again.
  func mayAnswer(_ entry: Entry, in host: Host) -> Bool {
    if AgentInput.refuse(Self.onlyYouAnswer) { return false }
    return answerable(entry, in: host)
  }

  /// The window `host` is (a browser window's, or a mini-window).
  func nsWindow(of host: Host) -> NSWindow? {
    switch host {
    case .window: return window(of: host).flatMap { services?.windows?.controller(of: $0)?.window }
    case .miniWindow(let tabID): return services?.miniWindows.window(for: tabID)
    }
  }

  /// A card's control was pressed or its card went (design rule M12): the page in `host` takes the keyboard back,
  /// unless something else took it meanwhile (a click elsewhere leaves it there).
  func keysBack(from host: Host, now: Bool = false) {
    guard let window = nsWindow(of: host) else { return }
    DispatchQueue.main.async { [weak self, weak window] in
      MainActor.assumeIsolated {
        guard let self, let window, window.firstResponder == nil || window.firstResponder === window else { return }
        switch host {
        case .window: self.window(of: host)?.refocusDisplayedPage()
        case .miniWindow: self.services?.miniWindows.controller(for: window)?.focusPage()
        }
      }
    }
  }

  // MARK: Held page questions

  /// The page questions a running job's unseen page holds for the person: a site permission and the camera or
  /// microphone, which the engine keeps open while held (`DewAgentTests`, the hidden pages' test). The rest are
  /// turned down (`AppEffects.turnedDownForJob`), but for a site asking only to send notifications, which waits on its
  /// page's own card (`onlyAsksToNotify`).
  static func holds(_ modal: ModalPresenter.Modal) -> Bool {
    switch modal {
    case .permission: return !modal.onlyAsksToNotify
    case .mediaCapture(let request, _, _): return !PromptCopy.isScreenShare(request.kinds)
    default: return false
    }
  }

  /// Who asks: the asking request's origin (an embedded frame asks for its own, D), else its page's site. An extension's
  /// own page asking for the camera or microphone: the extension by name, as its card says.
  static func asker(_ modal: ModalPresenter.Modal, tab: BrowserTab, extensions: ExtensionsSystem?) -> String {
    let origin: URL?
    switch modal {
    case .permission(let request, _): origin = request.origin
    case .mediaCapture(let request, _, _):
      if let name = ExtensionsSystem.name(asking: request.origin, in: extensions) { return name }
      origin = request.origin
    default: origin = nil
    }
    if let origin, origin.host() != nil { return PromptCopy.host(origin) }
    return tab.url.map(PromptCopy.host) ?? "The page"
  }

  /// A running job's unseen page asks something it holds: held for the person instead of turned down, its worker
  /// told once. False: not held (the caller turns it down or shows it).
  func hold(_ modal: ModalPresenter.Modal, for tab: BrowserTab) -> Bool {
    guard Self.holds(modal), let jobs = AppExtras.needsYouAgents, let services,
          let job = jobs.runningJobID(of: tab, services: services), jobs.isUnseenJobPage(tab, services: services),
          let wants = modal.promptWants else { return false }
    let info = Held(modalID: modal.id, tabID: tab.id, jobID: job, document: tab.liveState.documentGeneration,
                    site: Self.asker(modal, tab: tab, extensions: services.extensions), wants: wants, task: jobs.jobTask(of: tab, services: services))
    heldInfo[modal.id] = info
    held.present(modal, for: tab.id)
    watch(modal, info)
    jobs.tellWorker(of: tab, "\(info.site) \(info.asked); Dew asked the person. Carry on; you'll hear the answer.", services: services)
    weigh(info)
    refresh()
    return true
  }

  private func heldTab(_ info: Held) -> BrowserTab? { services?.library.tab(withID: info.tabID) }

  /// The person's answer, once, to the worker if its job still runs; an automatic ending tells it nothing.
  private func watch(_ modal: ModalPresenter.Modal, _ info: Held) {
    let id = modal.id
    weak let permission = modal.watchedPrompt as? WatchedPermissionRequest
    modal.watchedPrompt?.whenAnswered { [weak self] outcome in
      guard let self, let info = self.heldInfo.removeValue(forKey: id) else { return }
      self.removeNotification(info)
      self.held.remove(id: id)
      self.refreshSoon()
      // Chromium closed it (the asking frame went away): Dew's ending, nobody answered (B).
      if permission?.closedByEngine == true { info.automatic = true }
      guard !info.automatic, let tab = self.heldTab(info), let services = self.services else { return }
      let said: String
      switch outcome {
      case .allowed: said = "allowed it"
      case .denied: said = "didn't allow it"
      case .closed: said = "closed it without allowing it"
      }
      AppExtras.needsYouAgents?.tellWorker(of: tab, "\(info.site) \(info.asked): the person \(said).", services: services)
    }
  }

  /// Every presenter a page question can be in now: the held one, each window's, each mini-window's, each page's own.
  private var presenters: [ModalPresenter] {
    guard let services else { return [held] }
    let windows = services.windows?.open.filter { !$0.isClosed }.map(\.modals) ?? []
    return [held] + windows + services.miniWindows.tabs.compactMap { services.miniWindows.modals(for: $0.id) } + PageCards.allPresenters
  }

  /// The questions a held question's page asked, in whichever presenter they are now (`automatic`: Dew's own ending).
  private func settleHeld(where matches: (Held) -> Bool) {
    for presenter in presenters {
      for modal in presenter.all {
        guard let info = heldInfo[modal.id], matches(info) else { continue }
        settleAutomatically(modal, from: presenter)
      }
    }
  }

  /// Dew's own ending of a held question: the safe answer, a site permission's through `dismissUnseen`, which
  /// never counts toward Chromium's block of the site.
  func settleAutomatically(_ modal: ModalPresenter.Modal, from presenter: ModalPresenter) {
    let info = heldInfo[modal.id]
    info?.automatic = true
    presenter.remove(id: modal.id)
    switch modal {
    case .permission(let request, _): request.dismissUnseen()
    case .mediaCapture(let request, _, _): request.respond(allowed: [], remember: false)
    default: ModalPresenter.answerDefault(modal)
    }
    if let info, heldInfo.removeValue(forKey: modal.id) != nil { removeNotification(info) }
    refreshSoon()
  }

  /// The page navigated or closed (`AppEffects.pageQuestionsEnded`): its held questions end, wherever they are.
  func pageEnded(_ tabID: UUID) {
    settleHeld { $0.tabID == tabID }
  }

  /// Stop, or the job ending, at once: its held questions end, in every window.
  func jobEnded(_ jobID: UUID) {
    settleHeld { $0.jobID == jobID }
  }

  /// A held question's Go to it: its page's window back from the Dock, or its page beside its worker's chat; the
  /// question then moves into that window (`reveal`).
  private func goToHeld(_ modalID: String) {
    guard let info = heldInfo[modalID], let services, let tab = heldTab(info) else { return }
    if let window = services.windows?.open.first(where: { !$0.isClosed && ($0.displayedPrimaryTab === tab || $0.displayedSecondaryTab === tab) }),
       let ns = services.windows?.controller(of: window)?.window, ns.isMiniaturized {
      ns.deminiaturize(nil)
      ns.makeKeyAndOrderFront(nil)
    } else if let mini = services.miniWindows.window(for: tab.id) {
      if mini.isMiniaturized { mini.deminiaturize(nil) }
      mini.makeKeyAndOrderFront(nil)
    } else {
      services.windows?.showActiveWindow()
      // Its worker's chat in the hub's middle, the page beside it (as a click on the page's row in its folder does).
      if let owner = services.library.agentThread(owning: tab) { _ = services.actions.openAgentThreadChat(owner.id) }
      if !services.actions.showBesideThread(tab) { services.actions.goToTab(tab) }
      services.windows?.active?.refreshDisplayedTabs()
    }
    NSApp.activate()
    refreshSoon()
  }

  /// A held question is a card in `held` only (Go to it works by its id: a notification's click).
  func goToHeld(id modalID: String) { goToHeld(modalID) }

  /// The page's own cards (`PageCards`) when it shows on screen: in its mini-window, else in a window's pane.
  private func shownPresenter(of tab: BrowserTab) -> ModalPresenter? {
    guard let services else { return nil }
    if let mini = services.miniWindows.window(for: tab.id) {
      return Self.isOnScreen(mini) ? PageCards.presenter(for: tab.id) : nil
    }
    guard let windows = services.windows else { return nil }
    let shown = windows.open.contains { window in
      !window.isClosed && !window.requiresSignIn && (window.displayedPrimaryTab === tab || window.displayedSecondaryTab === tab)
        && Self.isOnScreen(window, in: windows)
    }
    return shown ? PageCards.presenter(for: tab.id) : nil
  }

  /// Held questions whose page is on screen now become that page's card, over the page (`PageCards`).
  private func reveal() {
    for modal in held.all {
      guard let info = heldInfo[modal.id], let tab = heldTab(info), let presenter = shownPresenter(of: tab) else { continue }
      held.remove(id: modal.id)
      presenter.present(modal, for: info.tabID)
      removeNotification(info)
    }
  }

  /// The pages `tabIDs` left this window's panes (`AppState.refreshDisplayedTabs`, `holdLanded`): their questions of a
  /// held kind, of a running job's page, go back to the list unanswered, before the rest are answered.
  func holdQuestions(of tabIDs: Set<UUID>, from presenter: ModalPresenter) {
    guard !tabIDs.isEmpty, let jobs = AppExtras.needsYouAgents, let services else { return }
    for modal in presenter.all where Self.holds(modal) && presenter.isPageQuestion(modal) {
      guard let tabID = presenter.asker(of: modal), tabIDs.contains(tabID), let tab = services.library.tab(withID: tabID),
            let job = jobs.runningJobID(of: tab, services: services) else { continue }
      moveToHeld(modal, tab: tab, job: job, from: presenter)
    }
  }

  /// The pages `tabIDs` left the screen (another page or workspace shown, the close light): their own cards stay with
  /// them (`PageCards`), but a running job's page's held kinds go back to the list unanswered.
  func holdQuestions(ofPages tabIDs: Set<UUID>) {
    for tabID in tabIDs {
      if let list = PageCards.existingPresenter(for: tabID) { holdQuestions(of: [tabID], from: list) }
    }
  }

  /// A window or mini-window is closing with its questions: a running job's pages' held kinds go back to the
  /// list unanswered first, so the caller's answering the rest no never counts as the person's; their workers aren't
  /// told again.
  func windowClosing(_ presenter: ModalPresenter) {
    holdQuestions(of: Set(presenter.all.compactMap(presenter.asker(of:))), from: presenter)
  }

  /// A window or mini-window off screen now (minimized, another Space, Dew hidden): its running jobs' pages' held-kind
  /// questions go back to the list, as at a pane leave.
  private func holdUnseen() {
    guard let services, let jobs = AppExtras.needsYouAgents else { return }
    for presenter in presenters where presenter !== held {
      for modal in presenter.all where Self.holds(modal) && presenter.isPageQuestion(modal) {
        guard let tabID = presenter.asker(of: modal), let tab = services.library.tab(withID: tabID),
              let job = jobs.runningJobID(of: tab, services: services),
              jobs.isUnseenJobPage(tab, services: services) else { continue }
        moveToHeld(modal, tab: tab, job: job, from: presenter)
      }
    }
  }

  private func moveToHeld(_ modal: ModalPresenter.Modal, tab: BrowserTab, job: UUID, from presenter: ModalPresenter) {
    presenter.remove(id: modal.id)
    if heldInfo[modal.id] == nil, let wants = modal.promptWants {
      // Asked while its page showed: the worker wasn't told it was held, and isn't now; its answer still reaches it.
      let info = Held(modalID: modal.id, tabID: tab.id, jobID: job, document: tab.liveState.documentGeneration,
                      site: Self.asker(modal, tab: tab, extensions: services?.extensions), wants: wants,
                      task: services.flatMap { AppExtras.needsYouAgents?.jobTask(of: tab, services: $0) })
      heldInfo[modal.id] = info
      watch(modal, info)
    }
    held.present(modal, for: tab.id)
    // A `dew dialog ask` waiting on it ends now, unanswered (I).
    heldWaiters.removeValue(forKey: modal.id)?()
    if let info = heldInfo[modal.id] { weigh(info) }
    refreshSoon()
  }

  /// `dew dialog ask`'s wait on a page question: `handler` once if it goes back to the list (`moveToHeld`).
  func whenHeld(_ modalID: String, _ handler: @escaping @MainActor () -> Void) { heldWaiters[modalID] = handler }

  func stopWaiting(_ modalID: String) { heldWaiters[modalID] = nil }

  /// `dew dialog dismiss` on a held question: automatic, so through `dismissUnseen`; never an allow.
  func dismissFromCommandLine(_ modal: ModalPresenter.Modal) {
    settleAutomatically(modal, from: held)
  }

  /// A held question's ✕ or an answer in its card: the person's own, as on its page. False: it isn't held any more
  /// (it moved into its page's window, or ended), so nothing is answered from the card (only once, through its owner).
  @discardableResult
  func answeredInCard(_ modal: ModalPresenter.Modal) -> Bool {
    guard held.owns(modal.id) else { return false }
    held.remove(id: modal.id)
    return true
  }

  // MARK: Keeping up with the screen

  /// A window's panes changed (`AppState.refreshDisplayedTabs`): worked out again when there's something to show.
  func panesChanged() {
    guard !held.all.isEmpty || !firstSeen.isEmpty else { return }
    refreshSoon()
  }

  /// A chat's ask that comes up or goes (read live, `liveAsks`) works the cards out again: nothing else says so.
  private func watchAsks() {
    guard !watchingAsks else { return }
    watchingAsks = true
    withObservationTracking {
      _ = askIDs()
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        self?.watchingAsks = false
        self?.refreshSoon()
      }
    }
  }

  /// The chats' asks' ids only, from their sources (`watchAsks`): a title or a streaming reply doesn't work them out
  /// again.
  private func askIDs() -> [String] {
    var ids: [String] = []
    // The agents' asks (`NeedsYouAgentExtras`).
    ids += AppExtras.needsYouAgents?.askIDs(self) ?? []
    ids += pageAskIDs()
    // Encrypted sync's cards: another device's key request, and this Mac's own ask (gone while the recovery code page
    // shows, which says the same).
    if let app = services?.windows?.active ?? services?.windows?.open.first {
      if let approval = app.keyRequestShown { ids.append(Self.keyRequestID(approval)) }
      if let ask = app.keyAskShown { ids.append("\(Self.keyAskID(ask)).\(DewCommands.showsRecoveryCode(app))") }
    }
    if let id = services?.extensions?.passwordDefaultAsking { ids.append(Self.passwordDefaultID(id)) }
    if let card = services?.extensions?.passwordAppCard { ids.append(Self.passwordAppID(card)) }
    return ids
  }

  /// Worked out again on the next turn (several window notifications arrive for one change).
  func refreshSoon() {
    guard !refreshQueued else { return }
    refreshQueued = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.refreshQueued = false
      self.refresh()
    }
  }

  /// What's on screen changed: the host again, held questions into the windows that show their pages now and out of
  /// those that don't, the chats' asks whose answer surface came on screen gone.
  func refresh() {
    watchAsks()
    let picked = pickHost()
    if host != picked { host = picked }
    reveal()
    holdUnseen()
    // Facts of questions no presenter holds any more (the engine closed one) go.
    let live = Set(presenters.flatMap(\.all).map(\.id))
    for (id, info) in heldInfo where !live.contains(id) {
      heldInfo[id] = nil
      removeNotification(info)
    }
    // Asks that settled: their first-seen times and ✕ go. An open Agent access ask between chats (moved into one with
    // another card up, where it waits its turn) has no card for a moment, but hasn't settled: it keeps both, by its
    // request.
    let betweenChats = services.flatMap { AppExtras.needsYouAgents?.openAskIDs(services: $0) } ?? []
    let liveIDs = Set(liveAsks().map(\.entry.id)).union(betweenChats).union(openKeyRequestIDs())
    firstSeen = firstSeen.filter { liveIDs.contains($0.key) }
    closedByPerson = closedByPerson.filter { liveIDs.contains($0) || $0.hasPrefix("held.") && heldInfo[String($0.dropFirst(5))] != nil }
    if !problems.isEmpty { problems = problems.filter { liveIDs.contains($0.key) } }
    // What's on screen changed what shows (M): the cards are worked out again only then, not on every window notification.
    let shown = shownNow()
    if shown != shownSignature {
      shownSignature = shown
      revision += 1
    }
    // A held question no card can show now (minimized, another Space, Dew hidden, a centered card up) gets its
    // notification weighed, once (E).
    if !canShowCards { held.all.compactMap { heldInfo[$0.id] }.forEach(weigh) }
    if let host, !cards(for: host).isEmpty, let window = window(of: host) { window.ensureOverlayLayer?(.corner) }
  }

  /// The host and the cards it would show, as ids (`revision`'s signature).
  private func shownNow() -> [String] {
    let asks = liveAsks().filter { !$0.reach.isOnScreen() }.map(\.entry.id)
    let host = host.map { "\($0)" } ?? "none"
    let standIns = testingSource?.cards.map(\.id) ?? []
    return [host] + (held.all.map { Self.heldEntryID($0.id) } + asks + standIns).filter { !closedByPerson.contains($0) }.sorted()
  }

  /// A held question's notification, weighed once: it goes up when no card can show it.
  private func weigh(_ info: Held) {
    guard !info.weighed, heldInfo[info.modalID] === info else { return }
    let posts = notifies(Self.heldEntryID(info.modalID))
    // While a card can show it, it's weighed again when that changes (`refresh`); once up, never again.
    guard posts else { return }
    info.weighed = true
    post(info)
  }

  // MARK: Notifications

  nonisolated static let heldAskKey = "dewHeldAsk"

  /// "Dew Agent needs you", where notifications are already allowed (not dev or test launches); its click shows the question.
  private func post(_ info: Held) {
    guard (NSApp.delegate as? AppDelegate)?.options.isDevOrTestLaunch == false else { return }
    let id = "dew.held-ask.\(UUID().uuidString)"
    info.notification = id
    let body = [info.task, "\(info.site) wants \(info.wants)"].compactMap { $0 }.joined(separator: ": ")
    let modalID = info.modalID
    AgentNotifications.shared.install()
    Task { @MainActor [weak self] in
      let center = UNUserNotificationCenter.current()
      let status = await center.notificationSettings().authorizationStatus
      guard status == .authorized || status == .provisional, self?.heldInfo[modalID]?.notification == id else { return }
      let content = UNMutableNotificationContent()
      content.title = "Dew Agent needs you"
      content.body = body
      content.sound = .default
      content.userInfo = [Self.heldAskKey: modalID]
      try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
      // Settled while it went up: it comes down (a late post included).
      if self?.heldInfo[modalID]?.notification != id {
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
      }
    }
  }

  private func removeNotification(_ info: Held) {
    guard let id = info.notification else { return }
    info.notification = nil
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
  }
}

/// Where cards from outside the app's own asks come from (`NeedsYou.testingSource`): the look renderer's stand-ins alone.
/// Observable, so the corner redraws when they change.
@MainActor
protocol NeedsYouCardSource: AnyObject {
  /// Drawn as live cards are, newest first.
  var cards: [NeedsYou.Entry] { get }
  /// An agent's ask a card's controls are drawn from (by the card's id).
  func ask(for entryID: String) -> AgentAsk?
}

// MARK: Quick and big asks

extension NeedsYou {
  /// Whether `entry`'s card answers it in place: a quick ask's answers on the card, with the ↗ Go to it on
  /// its title's line; else a big ask's card, Go to it only. A held page ask, an agent's ask, another
  /// Mac's ask and `dew ask-human` without `--reply` answer here; an outside agent's command whose call wraps to more
  /// than `promptLines` lines, a Dew Agent question with a message, words to type, many or long choices, Help, Set Up and a
  /// notice go there. A T3 Code thread's card has only its Open T3 here, and no Go to it.
  func answersInCard(_ entry: Entry) -> Bool {
    if heldModal(entry) != nil || agentAsk(entry) != nil { return true }
    if entry.kind == .t3Box || entry.kind == .keyRequest || entry.kind == .keyAsk || entry.kind == .passwordDefault
      || entry.kind == .passwordApp { return true }
    if entry.kind == .askHuman { return pageAskAnswersInCard(entry) }
    return AppExtras.needsYouAgents?.answersInCard(entry, needsYou: self) ?? false
  }

  /// The longest a hand-off's chip is on a card (1 to 3 of them, 24 characters or fewer each).
  static let chipLimit = 24
  /// An outside agent's call answered on the card wraps to at most this many lines in its well.
  static let promptLines = 3
  /// The well's words' width on a 350 pt card: its 11 pt insets and the well's 9 pt.
  static let wellTextWidth: CGFloat = 350 - 2 * 11 - 2 * 9

  /// An outside agent's call fits its card: it wraps to `promptLines` lines or fewer in the well (12 pt monospaced).
  static func callFits(_ call: String) -> Bool {
    let font = DewType.font(12, design: .monospaced)
    let height = (call as NSString).boundingRect(with: NSSize(width: wellTextWidth, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin], attributes: [.font: font]).height
    let line = NSLayoutManager().defaultLineHeight(for: font)
    return Int((height / line).rounded()) <= promptLines
  }
}
