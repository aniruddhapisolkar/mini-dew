import AppKit
import Observation
import DewCore

/// The shell's modals: confirmations ("sensitive operation"), page prompts (JS dialogs, permissions, HTTP auth,
/// external protocol) and the popup modal. They present in the same layer as the command system's general modals.
/// The main window has one (`AppState.modals`); each mini-window has its own for the
/// prompts of its page (`AppEffects.modals(for:)`).
@MainActor
@Observable
final class ModalPresenter {
  @MainActor enum Modal {
    case confirmation(ConfirmationRequest)
    case jsDialog(any JSDialogRequest, tabTitle: String?)
    case permission(any PermissionRequest, tabTitle: String?)
    /// `isPrivate`: asked by a private page (an Allow lasts as long as the page).
    case mediaCapture(any MediaCaptureRequest, tabTitle: String?, isPrivate: Bool)
    case httpAuth(any HTTPAuthRequest)
    case externalProtocol(any ExternalProtocolRequest)
    /// A site's device chooser (WebUSB, WebHID, Web Serial, Web Bluetooth).
    case deviceChooser(any DeviceChooserRequest)
    /// A site's question about files on the Mac (File System Access).
    case fileAccess(any FileAccessQuestion)
    /// A site's passkey request with a phone or a security key (Chromium patch 0029).
    case passkey(any PasskeyRequest)
    /// A fill picked in the list under a field, asking for Touch ID in Dew's card (`FillAsk`): only the person answers it.
    case fillAsk(FillAsk)
    case popup(any BrowserHandle, sourceTabID: UUID)
    /// After an update, or What's New in the app menu (`WhatsNewModalView`): what the update card shows
    /// (`WhatsNewHistory.card(afterUpdateFrom:…)`, `menuCard`).
    case whatsNew(WhatsNewCard)
    /// "Claude Code wants to control github.com" (`AgentPermissions`): only the person answers it, never `dew`.
    case agentPermission(AgentQuestion)
    /// "Let Claude Code use Dew?" while AI agents are off (`AgentPermissions.askToTurnOn`): only the person answers it.
    case agentSwitch(AgentSwitchQuestion)
    /// "Codex wants to send example.com a file" (`AgentPermissions.askToGiveFiles`): only the person answers it.
    case agentFiles(AgentFileQuestion)
    /// Set Up with Dew's preview ("Your new setup", `ModalsExtras.setupPreview`), opened from its card's Open: Apply, Edit in
    /// chat or Not now. Closed without one, the card in the chat still waits.
    case setupPreview(any SetupPreviewModal)

    /// Dew's own questions about agents, which only the person answers.
    var isAgentQuestion: Bool {
      switch self {
      case .agentPermission, .agentSwitch, .agentFiles: return true
      default: return false
      }
    }

    /// An agent's question as the modal that shows it.
    static func agent(_ ask: AgentAsk) -> Modal? {
      switch ask {
      case let question as AgentQuestion: return .agentPermission(question)
      case let question as AgentSwitchQuestion: return .agentSwitch(question)
      case let question as AgentFileQuestion: return .agentFiles(question)
      default: return nil
      }
    }

    var id: String {
      switch self {
      case .whatsNew: return "whatsNew"
      // Each proposal's own: closing or replacing one never takes another chat's.
      case .setupPreview(let model): return model.sheetID
      case .agentPermission(let q): return "agent.\(q.id.uuidString)"
      case .agentSwitch(let q): return "agentSwitch.\(q.id.uuidString)"
      case .agentFiles(let q): return "agentFiles.\(q.id.uuidString)"
      case .confirmation(let c): return "confirm.\(c.title)"
      case .jsDialog(let r, _): return "js.\(ObjectIdentifier(r).hashValue)"
      case .permission(let r, _): return "perm.\(ObjectIdentifier(r).hashValue)"
      case .mediaCapture(let r, _, _): return "media.\(ObjectIdentifier(r).hashValue)"
      case .httpAuth(let r): return "auth.\(ObjectIdentifier(r).hashValue)"
      case .externalProtocol(let r): return "ext.\(ObjectIdentifier(r).hashValue)"
      case .deviceChooser(let r): return "device.\(ObjectIdentifier(r).hashValue)"
      case .fileAccess(let r): return "files.\(ObjectIdentifier(r).hashValue)"
      case .passkey(let r): return "passkey.\(ObjectIdentifier(r).hashValue)"
      case .fillAsk(let r): return "fill.\(ObjectIdentifier(r).hashValue)"
      case .popup(let b, _): return "popup.\(b.id.rawValue)"
      }
    }

    var isPopup: Bool { if case .popup = self { return true } else { return false } }
  }

  /// Every question this presenter owns, oldest first: the centered ones (`stack`) and the corner ones (`corner`).
  private(set) var all: [Modal] = [] {
    didSet {
      centeredChanged()
      // A question no list holds any more (answered, ended): its placement goes. One that moved to another list keeps
      // it, whichever side of the move came first.
      let gone = oldValue.map(\.id).filter { id in !Self.anyHolds(id) }
      if !gone.isEmpty { PageCards.forgetPlaced(gone); Self.forgetAskers(gone) }
      notePlacedOnTop()
      onStackChange?()
    }
  }
  /// Every list alive (a window's, a page's, a mini-window's, the needs-you holder): `anyHolds`.
  private static let live = NSHashTable<ModalPresenter>.weakObjects()

  init() { Self.live.add(self) }

  /// Some list holds the question `id`.
  private static func anyHolds(_ id: String) -> Bool {
    live.allObjects.contains { list in list.all.contains { $0.id == id } }
  }

  /// The card on top at the last change of `all` (`notePlacedOnTop`).
  @ObservationIgnored private var topID: String?

  /// A site's question come up on top of this list, whichever layer draws it (a page's, the window's or a mini-window's
  /// modal layer): its answers wait out a double-click interval from now (`PageCards.answerWaiting`). A page's card layer
  /// starts it again as the card attaches or moves.
  private func notePlacedOnTop() {
    let top = current
    guard top?.id != topID else { return }
    topID = top?.id
    if let top, PageCards.answerWaits(top) { PageCards.notePlaced(top.id) }
  }
  /// Told after every change of `all` (`PageCards`: a page's cards are drawn by a hosting view of their own).
  @ObservationIgnored var onStackChange: (() -> Void)?
  /// The ids of the questions shown at the window's top right instead of centered: decided as each is presented
  /// (`showsInCorner`).
  private var cornerIDs: Set<String> = [] {
    didSet { centeredChanged() }
  }
  /// The centered cards, oldest first: what the modal layer draws, its backdrop, mouse shield and keys read.
  var stack: [Modal] { all.filter { !cornerIDs.contains($0.id) } }
  /// The cards at the window's top right, oldest first (`NeedsYouCornerView` draws them, newest on top).
  var corner: [Modal] { all.filter { cornerIDs.contains($0.id) } }
  /// The centered card on top: a corner card is never "the" modal (no dim, no key handling).
  var current: Modal? { all.last { !cornerIDs.contains($0.id) } }
  /// A centered card showed at the last change of `all` or `cornerIDs` (`onShownChange`).
  @ObservationIgnored private var centeredShown = false

  /// The last centered card went, however it went (answered, dismissed, taken with its page, moved to the corner as its
  /// pop-up closed): `onShownChange(false)`. Corner cards take no keyboard, so they count for nothing.
  private func centeredChanged() {
    let now = all.contains { !cornerIDs.contains($0.id) }
    if centeredShown, !now { onShownChange?(false) }
    centeredShown = now
  }
  /// The page each question was asked for (by modal id; a popup's is its `sourceTabID`): `dew` answers a page's question
  /// with the page in reach, and a page's site questions end with its document (`endPageQuestions()`).
  @ObservationIgnored private var askers: [String: UUID] = [:]

  /// Called when a modal is presented so deferred overlay layers can mount on demand (`corner`: it shows in the corner
  /// layer, not the modal layer).
  @ObservationIgnored var onPresent: (@MainActor (_ corner: Bool) -> Void)?

  /// The kinds that show at the top right: the agent boxes, Dew's own questions about agents. A page's questions (a
  /// site's permission, camera / microphone, opening another app, a device chooser, files) are its own cards, centered
  /// over the page (`PageCards`); a confirmation, What's New and the setup preview stay centered over the window.
  static func movesToCorner(_ modal: Modal) -> Bool {
    switch modal {
    case .agentPermission, .agentSwitch, .agentFiles: return true
    default: return false
    }
  }

  /// The window draws a corner layer (`NeedsYouLayer`, set up by `MainWindowController.makeRootView`): without one
  /// every question stays centered.
  static var hasCorner = false

  /// `modal` shows in the corner: Dew's own questions about agents (asked for no page), where the window draws one.
  private func showsInCorner(_ modal: Modal) -> Bool { Self.hasCorner && Self.movesToCorner(modal) }

  /// `modal` is one of this presenter's corner cards.
  func isInCorner(_ modal: Modal) -> Bool { cornerIDs.contains(modal.id) }

  /// `id` is one of this presenter's questions, centered or in the corner (an answer re-checks its question is still open).
  func owns(_ id: String) -> Bool { all.contains { $0.id == id } }
  /// The first centered card is about to come up (true: before anything of it mounts or takes the keyboard, so what had
  /// it is still there) or the last one went (false), however it went: answered, dismissed, taken with its page, moved
  /// to the corner (`AppState.shellModalShownChanged`: the keyboard goes back to where it was, design rule M12). Corner
  /// cards take no keyboard and count for nothing.
  @ObservationIgnored var onShownChange: (@MainActor (_ showing: Bool) -> Void)?

  func present(_ modal: Modal, for tabID: UUID? = nil) {
    let corner = showsInCorner(modal)
    if !corner, stack.isEmpty { onShownChange?(true) }
    onPresent?(corner)
    // Where it shows first, so whoever reads the list as it changes (`onStackChange`, `onShownChange`) sees a corner card
    // in the corner: with the change first, an agent's box was for a moment the centered card on top (over a Peek, a
    // question over it: `PeekQuestionKeyboard` took the Peek's keyboard).
    if corner { cornerIDs.insert(modal.id) } else { cornerIDs.remove(modal.id) }
    // One change: a modal shown again on its own never leaves the centered cards empty in between (`onShownChange`).
    all = all.filter { $0.id != modal.id } + [modal]
    prune()
    askers[modal.id] = tabID
    // A dialog its page no longer waits for (it went to another site or closed) goes, from wherever it shows now.
    // So do a device chooser and a file question (the page went away, or to another site).
    let id = modal.id
    switch modal {
    case .jsDialog(let request, _): request.onEngineCancel = { [weak self] in self?.remove(id: id) }
    case .deviceChooser(let request): request.onClose = { [weak self] in self?.remove(id: id) }
    case .permission(let request, _): request.onClose = { [weak self] in self?.remove(id: id) }
    case .fileAccess(let question): question.onClose = { [weak self] in self?.remove(id: id) }
    case .fillAsk(let ask): ask.onClose = { [weak self] in self?.remove(id: id) }
    // A passkey the page got shows "Signed in" / "Passkey saved" for a moment first (its card reads `didSucceed`).
    case .passkey(let request):
      let key = ObjectIdentifier(request)
      request.onClose = { [weak self] succeeded in
        // A card asking for Touch ID itself stays past Chromium's close: it goes once the store has its answer.
        guard !PasskeyModal.holds(key) else { return }
        guard succeeded else { self?.remove(id: id); return }
        Task { @MainActor [weak self] in
          try? await Task.sleep(for: PasskeyModalView.doneDuration)
          self?.remove(id: id)
        }
      }
    default: break
    }
  }

  /// The facts of questions no longer here go. (What a page asked while its pop-up was up is its page's next card once
  /// the pop-up goes, `PageCards`: nothing moves.)
  private func prune() {
    let ids = Set(all.map(\.id))
    askers = askers.filter { ids.contains($0.key) }
    cornerIDs.formIntersection(ids)
  }

  /// The centered card on top, answered its safe default (Esc, a click beside it). Corner cards take no window-wide keys.
  func dismiss() {
    guard let index = all.lastIndex(where: { !cornerIDs.contains($0.id) }) else { return }
    let top = all.remove(at: index)
    prune()
    Self.answerDefault(top)
  }

  /// The newest question, centered or in the corner, answered its safe default (test clean-ups).
  func dismissNewest() {
    guard let top = all.popLast() else { return }
    prune()
    Self.answerDefault(top)
  }

  /// Removes without answering (the answer was already given).
  func remove(id: String) {
    all.removeAll { $0.id == id }
    prune()
  }

  /// Removes every question without answering: the caller settles each modal.
  func take() -> [Modal] {
    let taken = all
    all = []
    prune()
    return taken
  }

  /// A site's question (a permission, the camera or microphone, a device, files, a passkey, opening another app, a fill
  /// picked in its field's list), asked
  /// by a page with no pop-up of its up (a pop-up's questions are its opener's: they stay with the pop-up): it goes with
  /// the document that asked (`endPageQuestions()`), and a running job's page's goes back to the needs-you list when the
  /// page leaves the screen (`NeedsYou.holdQuestions(of:from:)`). Opening another app is one too: a card left
  /// up after its page navigated or closed would open the app the old page asked for.
  func isPageQuestion(_ modal: Modal) -> Bool {
    switch modal {
    // A fill's card goes with its page too: over the next page it would fill nothing (`FillAsk`).
    case .permission, .mediaCapture, .externalProtocol, .deviceChooser, .fileAccess, .passkey, .fillAsk: break
    default: return false
    }
    guard let asker = askers[modal.id] else { return false }
    return !all.contains { if case .popup(_, let source) = $0 { return source == asker } else { return false } }
  }

  /// The page's site questions (`isPageQuestion`) go with the document that asked (a reload, a link, its browser closed):
  /// Chromium no longer waits on them, and a card left up answered nothing. Answered as a click beside them is. A page
  /// that only left the screen keeps them, unanswered, shown again with it (`PageCards`).
  func endPageQuestions() {
    let gone = all.filter(isPageQuestion)
    guard !gone.isEmpty else { return }
    all.removeAll { modal in gone.contains { $0.id == modal.id } }
    prune()
    gone.forEach(Self.answerDefault)
  }

  /// The alert, confirm or prompt `tabID`'s page is waiting on.
  func jsDialog(of tabID: UUID) -> Modal? {
    all.first { if case .jsDialog = $0 { return askers[$0.id] == tabID } else { return false } }
  }

  /// The page that asked (a popup's: its opener).
  func asker(of modal: Modal) -> UUID? {
    if case .popup(_, let sourceTabID) = modal { return sourceTabID }
    return askers[modal.id]
  }

  func dismissPopup(browserID: BrowserID) {
    all.removeAll { if case .popup(let b, _) = $0 { return b.id == browserID } else { return false } }
    settleAsked { $0.id == browserID }
    prune()
  }

  /// `popup` went to another document: the open-app questions its document before asked are answered Cancel.
  func popupNavigated(_ popup: any BrowserHandle) {
    settleAsked { $0 === popup }
    prune()
  }

  /// The open-app questions a pop-up asked go with it, answered Cancel: a card left up over its opener
  /// could launch the app for a document that's gone.
  private func settleAsked(byPopup matches: (any BrowserHandle) -> Bool) {
    let gone = all.filter { if case .externalProtocol(let r) = $0, let popup = r.askingPopup { return matches(popup) } else { return false } }
    guard !gone.isEmpty else { return }
    all.removeAll { modal in gone.contains { $0.id == modal.id } }
    gone.forEach(Self.answerDefault)
  }

  /// The Peek, or the pop-up over one, that asked each question it showed over it (`AppEffects.ask`), or the extension's
  /// popup or side panel that asked one shown on its page (`present(mediaCapture:extensionPage:)`), by question,
  /// whichever list holds the question now (a mini-window hands its cards to a browser window). By the handle itself: its
  /// `id` changes once its browser is gone, as its close comes (`TabRuntime.registeredID(of:)`).
  static var askedOverPeek: [String: ObjectIdentifier] = [:]

  /// Questions no list holds any more (answered, ended): who asked them over a Peek goes too (`askedOverPeek`), on the
  /// next turn, once a card taken off one list to show on another (a mini-window's hand-off, `withdrawPopup`) is there.
  /// A question's id is its request's address, which the next request can be given: a stale entry would take that one.
  private static func forgetAskers(_ ids: [String]) {
    let asked = ids.filter { askedOverPeek[$0] != nil }
    guard !asked.isEmpty else { return }
    Task { @MainActor in
      for id in asked where !anyHolds(id) { askedOverPeek[id] = nil }
    }
  }

  /// The questions with these ids off this list, unanswered: the caller settles each (`ModalCards.askerGone`).
  func take(ids: Set<String>) -> [Modal] {
    let taken = all.filter { ids.contains($0.id) }
    guard !taken.isEmpty else { return [] }
    all.removeAll { ids.contains($0.id) }
    prune()
    return taken
  }

  /// `popup` is among these questions.
  func holds(_ popup: any BrowserHandle) -> Bool {
    all.contains { if case .popup(let b, _) = $0 { return b === popup } else { return false } }
  }

  /// `popup` leaves this list to show in another (an extension's window moving to the page in front), unanswered, with
  /// the questions over it its own document asked (`isAsked(_:by:)`, or any it asked over a Peek: `askedOverPeek`; a
  /// pop-up's questions are filed as its opener's): returned, in order, to show over it in its new list. Its page's own
  /// questions stay with the page.
  func withdrawPopup(_ popup: any BrowserHandle) -> [Modal] {
    guard let index = all.firstIndex(where: { if case .popup(let b, _) = $0 { return b === popup } else { return false } }),
          case .popup(_, let sourceID) = all[index] else { return [] }
    let questions = all[(index + 1)...].filter {
      !cornerIDs.contains($0.id) && askers[$0.id] == sourceID
        && (Self.isAsked($0, by: popup) || Self.askedOverPeek[$0.id] == ObjectIdentifier(popup))
    }
    let gone = Set(questions.map(\.id) + [all[index].id])
    all.removeAll { gone.contains($0.id) }
    prune()
    return questions
  }

  /// `modal` is a question `popup`'s document asked: one from its origin (an extension's window's is its
  /// `chrome-extension://` one, which no page has), or the open-app question it asked. A question without an origin (a
  /// device chooser, a passkey) can't be told apart from its page's: it stays with the page.
  static func isAsked(_ modal: Modal, by popup: any BrowserHandle) -> Bool {
    guard let own = popup.state.url.flatMap(originKey) else { return false }
    let asked: URL?
    switch modal {
    case .jsDialog(let request, _): asked = request.origin
    case .permission(let request, _): asked = request.origin
    case .mediaCapture(let request, _, _): asked = request.origin
    case .httpAuth(let request): asked = request.origin
    case .fileAccess(let question): asked = question.origin
    case .externalProtocol(let request):
      if let asking = request.askingPopup { return asking === popup }
      asked = request.origin
    default: return false
    }
    return asked.flatMap(originKey) == own
  }

  /// A URL's origin as a key: scheme, host and port.
  private static func originKey(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: false)?.lowercased() else { return nil }
    return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
  }

  /// By identity (a closing handle's `id` may already have changed).
  func dismissPopup(_ popup: any BrowserHandle) {
    all.removeAll { if case .popup(let b, _) = $0 { return b === popup } else { return false } }
    settleAsked { $0 === popup }
    prune()
  }

  /// Dropping a prompt answers the safe default (cancel / deny).
  static func answerDefault(_ modal: Modal) {
    switch modal {
    case .jsDialog(let r, _): r.respond(accept: false, text: nil)
    case .permission(let r, _): r.respond(.dismiss, remember: false)
    case .mediaCapture(let r, _, _): r.respond(allowed: [], remember: false)
    case .httpAuth(let r): r.respond(username: nil, password: nil)
    case .externalProtocol(let r): r.respond(open: false, remember: false)
    case .deviceChooser(let r): r.dismiss()
    case .fileAccess(let r): r.respond(.dismiss)
    case .passkey(let r): r.perform(.cancel)
    // No fill.
    case .fillAsk(let r): r.finish(false)
    case .confirmation(let c): c.onDismiss?()
    case .popup, .whatsNew: break
    case .setupPreview(let model): model.onClose()
    // Closed without an answer (a click beside it, signing out): the waiting commands are refused, nothing is remembered.
    case .agentPermission(let q): (NSApp.delegate as? AppDelegate)?.agentPermissions?.dismissed(q)
    // As Not now.
    case .agentSwitch(let q): (NSApp.delegate as? AppDelegate)?.agentPermissions?.dismissed(q)
    // Nothing is given.
    case .agentFiles(let q): (NSApp.delegate as? AppDelegate)?.agentPermissions?.dismissed(q)
    }
  }
}

/// A download row (downloads side view + top-bar progress glyph).
@MainActor
@Observable
final class DownloadEntry: Identifiable {
  let id: Int
  /// The file's name as it is now (Dew Agent may have renamed it, `tidied`).
  var filename: String
  var destination: URL?
  var received: Int64 = 0
  var total: Int64 = -1
  var state: DownloadState = .inProgress
  /// Safe Browsing flagged the file: it waits for Keep (`item.keepDangerous()`) or delete (`item.cancel()`).
  var danger: DownloadDanger = .none
  let startedAt = Date()
  /// Dew Agent gave the file a clear name (Tidy Downloads); nil once undone.
  var tidied: DownloadRename?
  /// The page it came from, as it was when the download started (Tidy Downloads names the file from it), and whether
  /// Dew Agent is off for it (a private page, or no page known): then nothing of it is sent.
  @ObservationIgnored var source: DownloadSource
  @ObservationIgnored var dewAgentIsOff = true
  /// Safe Browsing flagged it at some point (kept or not): Tidy Downloads leaves its name.
  @ObservationIgnored var wasFlagged = false
  /// Reading the clicked link's text in the page (Tidy Downloads waits for it before naming the file).
  @ObservationIgnored var linkTextRead: Task<Void, Never>?
  /// Tidy Downloads looked at it already (the engine may report the end more than once).
  @ObservationIgnored var tidyAsked = false
  /// Opened in a Dew page (a PDF): the file keeps its name, so that page can load it again.
  @ObservationIgnored var openedInDew = false
  /// Where the file is when Dew moved it (a rename, an undo); the engine keeps reporting where it finished.
  @ObservationIgnored private var movedTo: URL?
  @ObservationIgnored weak var item: (any DownloadItem)?
  init(item: any DownloadItem) {
    id = item.id
    filename = DownloadNaming.shownName(suggested: item.suggestedFilename, destination: item.destination)
    // The name the site offered: Tidy Downloads names from it (and reads the file's own name when it renames).
    source = DownloadSource(originalName: item.suggestedFilename)
    self.item = item
    update(from: item)
  }
  func update(from item: any DownloadItem) {
    destination = movedTo ?? item.destination
    // The name it's saved under ("name (1).ext" beside a file of the same name), not the one offered; once Dew moved it,
    // the moved name stays (`moved(to:)`).
    if movedTo == nil {
      let shown = DownloadNaming.shownName(suggested: item.suggestedFilename, destination: item.destination)
      if shown != filename { filename = shown }
    }
    received = item.receivedBytes
    total = item.totalBytes
    state = item.state
    danger = item.danger
    if danger != .none { wasFlagged = true }
  }
  /// Dew renamed the file (`tidied` set or cleared by the caller).
  func moved(to url: URL) {
    movedTo = url
    destination = url
    filename = url.lastPathComponent
  }
  var progress: Double { total > 0 ? Double(received) / Double(total) : 0 }
  var isActive: Bool { state == .inProgress || state == .paused }
}

@MainActor
@Observable
final class DownloadsModel {
  private(set) var entries: [DownloadEntry] = []
  var hasDownloads: Bool { !entries.isEmpty }
  var activeEntries: [DownloadEntry] { entries.filter(\.isActive) }
  /// Aggregate progress of running downloads (top-bar 25×2 bar), nil when none run. Read live, it follows every engine
  /// tick: the top bar's glyph reads `glyphProgress` instead.
  var aggregateProgress: Double? {
    let active = activeEntries
    guard !active.isEmpty else { return nil }
    let total = active.reduce(Int64(0)) { $0 + max($1.total, 0) }
    guard total > 0 else { return 0 }
    return Double(active.reduce(Int64(0)) { $0 + $1.received }) / Double(total)
  }

  // MARK: The top bar's glyph, 4 times a second

  /// `aggregateProgress` for the top bar's downloads glyph (`DownloadsGlyph`), written at most 4 times a second: the
  /// engine reports every received chunk, many a frame on a fast
  /// link, and the glyph reading each entry's bytes laid out the window's root hosting view on every one. A tick within
  /// 250 ms of the last write waits for one trailing write at the end of that interval, which shows the progress as it is
  /// then (the latest value). A download starting, finishing, failing or canceled (the running set changed) is written
  /// at once. Only the glyph reads it; the downloads side view keeps the live values. `DEW_DOWNLOADS_GLYPH_EVERY_TICK=1`:
  /// the glyph reads `aggregateProgress` live, as before.
  private(set) var glyphProgress: Double?
  static let glyphEveryTick = ProcessInfo.processInfo.environment["DEW_DOWNLOADS_GLYPH_EVERY_TICK"] == "1"
  static let glyphInterval: Duration = .milliseconds(250)
  /// Writes of `glyphProgress`, and the glyph's body runs (perf harness; a provisional diagnostic, never a score).
  static var glyphWrites = 0
  static var glyphBodies = 0
  @ObservationIgnored private let scheduler: any ShellScheduler
  @ObservationIgnored private var glyphLastWrite: ContinuousClock.Instant?
  @ObservationIgnored private var glyphTrailing: ScheduledWork?
  /// The running downloads the last write saw.
  @ObservationIgnored private var glyphRunning: [Int] = []

  init(scheduler: any ShellScheduler = ClockScheduler()) {
    self.scheduler = scheduler
  }

  /// A download started or was reported (`AppEffects.downloadUpdated`): the glyph's progress follows, at most 4 times a
  /// second.
  func refreshGlyph() {
    guard !Self.glyphEveryTick else { return }
    if activeEntries.map(\.id) != glyphRunning {
      writeGlyph()
      return
    }
    let now = ContinuousClock.now
    if let last = glyphLastWrite, now - last < Self.glyphInterval {
      // The trailing write reads the progress when it runs: later ticks in the interval have nothing to add.
      guard glyphTrailing == nil else { return }
      glyphTrailing = scheduler.schedule(after: Self.glyphInterval - (now - last)) { [weak self] in
        guard let self else { return }
        self.glyphTrailing = nil
        self.writeGlyph()
      }
      return
    }
    writeGlyph()
  }

  private func writeGlyph() {
    // A trailing write the main actor ran late is overtaken by this one.
    glyphTrailing?.cancel()
    glyphTrailing = nil
    glyphLastWrite = .now
    glyphRunning = activeEntries.map(\.id)
    let progress = aggregateProgress
    // Unchanged (a paused download's ticks): the glyph is left alone.
    guard progress != glyphProgress else { return }
    Self.glyphWrites += 1
    glyphProgress = progress
  }

  @discardableResult
  func start(_ item: any DownloadItem) -> DownloadEntry {
    let e = DownloadEntry(item: item)
    entries.insert(e, at: 0)
    refreshGlyph()
    return e
  }
  func entry(for item: any DownloadItem) -> DownloadEntry? { entries.first { $0.id == item.id } }
  func entry(id: Int) -> DownloadEntry? { entries.first { $0.id == id } }
  func clearInactive() { entries.removeAll { !$0.isActive } }
}

/// Bridges model/runtime side effects to a window's UI (toasts, undo, modals, panels, mini-windows, downloads). Each
/// browser window has one; `BrowserWindows` passes each effect to the right window's.
@MainActor
final class AppEffects: ActionEffects, TabRuntimeHost {
  unowned let app: AppState
  /// The app's mini-windows (from any window).
  var miniWindows: MiniWindowRegistry { app.services.miniWindows }

  init(app: AppState) { self.app = app }

  var miniWindowTabs: [BrowserTab] { miniWindows.tabs }

  // MARK: ActionEffects

  func present(toast: ActionToast) {
    let role: Toast.IconColorRole = toast.sentiment == .negative ? .failure : (toast.primary ? .accent : .accentAlt)
    var action: Toast.Action?
    if toast.showsUndo {
      // Undo's first enabled key (remapped ones too), as tooltips and menus show it; none: no key caps.
      let hint = app.keycaps(.undoLastAction)
      action = Toast.Action(title: "Undo", shortcutHint: hint) { [weak app] in app?.undo() }
    } else if let title = toast.actionTitle, let perform = toast.action {
      action = Toast.Action(title: title, perform: perform)
    }
    let id = toast.showsUndo ? "undo.\(toast.title)" : UUID().uuidString
    app.toasts.dismiss(id: id)
    app.toasts.post(Toast(id: id, title: toast.title, text: toast.subtitle ?? "", icon: toast.icon, iconColorRole: role,
                          sticky: toast.sticky, showsDismissButton: toast.sticky, action: action))
  }

  func registerUndo(title: String, menuName: String?, stack: Bool, scope: UndoScope, undo: @escaping @MainActor () -> Void,
                    cleanup: (@MainActor () -> Void)?) {
    app.undoStack.push(title: title, menuName: menuName, stackUndo: stack, scope: scope, undo: undo, cleanup: cleanup ?? {})
  }
  var undoChangeCount: Int? { app.undoStack.changeCount }
  func removeLastUndo() { app.undoStack.removeLast() }

  func present(confirmation: ConfirmationRequest) { app.modals.present(.confirmation(confirmation)) }
  func dismissModal() { app.modals.dismiss() }
  func unload(_ tab: BrowserTab) {
    miniWindows.close(tabID: tab.id)
    // Taken from its pane just before (Free (unload) by hand, `BrowserActions.unloadByHand`): the pane lets go of it
    // first, or the window's visibility pass, seeing it still displayed, would make its browser again.
    if !tab.liveState.pendingDeletion, app.displayedPrimaryTab === tab || app.displayedSecondaryTab === tab, !app.panesWouldShow(tab) {
      app.refreshDisplayedTabs(immediately: true)
    }
    if tab.liveState.pendingDeletion {
      PageCards.pageClosed(tab, app: app)
      app.autoCollapseAskDewIfNeeded()
    }
    // A closed page (marked done before its unload): its browser closes after the window's commit.
    app.runtime.unload(tab, afterCommit: tab.liveState.pendingDeletion)
  }

  /// The group move's offer: how many links the profile's other workspaces have, with "Choose…"
  /// (`MoveLinkRulesModalView`); it stays until answered or closed. Nothing moves by itself.
  func offerLinkRuleMove(to workspace: Workspace) {
    let count = app.actions.linkRuleGroups(movableTo: workspace).reduce(0) { $0 + $1.rules.count }
    guard count > 0 else { return }
    let id = workspace.id
    let profile = app.library.profile(of: workspace).name
    present(toast: ActionToast(title: "\(count) \("link".pluralize(count: count)) from \(profile)’s other workspaces could open here",
                               subtitle: workspace.titleWithIcon(), icon: "arrow.triangle.branch", sticky: true, actionTitle: "Choose",
                               action: { [weak app] in app?.commandSystem?.env.modals.present(.moveLinkRules(workspaceID: id)) }))
  }

  /// Profile / Incognito changed: the workspace's pages move to the new profile (shown ones reload there now,
  /// mini-windows stay open), then visibility and activation are re-applied to the new browsers. The extensions its
  /// workspace scope adds follow it to its new Chromium profile.
  func workspaceProfileDidChange(_ workspace: Workspace) {
    app.engine.extensions.isolatedProfileExtensionsDidChange()
    guard !app.runtime.workspaceProfileDidChange(workspace).isEmpty else { return }
    app.refreshDisplayedTabs(immediately: true)
  }

  /// Pages whose own profile changed (Settings › Advanced › Experimental "Per-page profiles"): each loaded one moves to the
  /// profile it belongs in now, as a workspace's do, and the extensions a profile only pages use get follow.
  func pageProfilesDidChange(_ tabs: [BrowserTab]) {
    app.engine.extensions.isolatedProfileExtensionsDidChange()
    guard !app.runtime.pageProfilesDidChange(tabs).isEmpty else { return }
    app.refreshDisplayedTabs(immediately: true)
  }

  /// A deleted profile's cookies and site data (`BrowserActions.deleteProfile`, after its pages moved out).
  func deleteProfileData(_ profile: ProfileKind) {
    app.runtime.savedSiteSettings.profileDeleted(profile)
    let engine = app.engine
    Task { @MainActor in await engine.deleteProfileData(profile) }
  }

  func setSplitScreen(open: Bool) {
    if open {
      if app.rightPanel.showHover { app.rightPanel.showHover = false }
      app.rightPanel.sideViewType = .sideWebView
    }
    app.rightPanel.showing = open
    if open { app.fitAgentPageAtOpen() }
    app.refreshDisplayedTabs()
  }

  var isSplitScreenOpen: Bool { app.rightPanel.showing && app.rightPanel.sideViewType == .sideWebView }

  /// Out while it's opening too (`showing` reads its width, which comes a step later). An extension's own view (its
  /// popup or side panel docked there) isn't one to put back: it goes when the panel is taken, so there is nothing to
  /// say for it (`nil`). Shut, its view is the one it opens on next (`viewOnNextOpen`: the side home after a ✕), so an
  /// undo puts that back.
  var rightPanelShown: RightPanelShown? {
    guard !app.rightPanel.sideViewType.isModal else { return nil }
    return RightPanelShown(showing: app.rightPanel.isShowingOrOpening, view: app.rightPanel.viewOnNextOpen)
  }

  var isRightPanelHoverPreview: Bool { app.rightPanel.showHover }
  var isRightPanelModal: Bool { app.rightPanel.sideViewType.isModal && app.rightPanel.isShowingOrOpening }

  func restoreRightPanel(_ shown: RightPanelShown) {
    guard rightPanelShown != shown || app.rightPanel.showHover else { return }
    if app.rightPanel.showHover { app.rightPanel.showHover = false }
    if shown.showing {
      app.rightPanel.sideViewType = shown.view
      app.rightPanel.showing = true
    } else {
      // Closed first, as it shows now; its view changes behind it (as an extension's side panel is hidden).
      app.rightPanel.showing = false
      app.rightPanel.sideViewType = shown.view
    }
    app.refreshDisplayedTabs()
  }

  func updateExtensionSidePanelReturn(wantsSideOpen: Bool) {
    app.rightPanel.updateSplitReturn(wantsSideOpen: wantsSideOpen)
  }

  func showSideHome() {
    if app.rightPanel.sideViewType == .sideWebView { app.rightPanel.sideViewType = .home }
  }

  /// A page the user went to shows on the next main-loop turn (not after the 100 ms debounce of background refreshes).
  func didActivate(_ tab: BrowserTab) {
    // The window went to this page: a Peek over another page here closes on the refresh (`closePeekIfWindowMovedOn`).
    app.pageActivatedSinceRefresh = tab.id
    app.refreshDisplayedTabs(nextTurn: true)
  }

  func willSwitchWorkspace(from: Workspace?, to: Workspace) {
    app.pendingNewPageCommandBar = false
    // End any active strip-origin drag and its provisional hover before `followPair` reads or opens the destination
    // workspace's right panel, preserving any pre-existing `beforePair` snapshot on `to` (2026-12-07).
    app.dragController.strip?.cancelDragForWorkspaceSwitch(beforeFollowPair: true)
    // Collapse Ask Dew before `followPair` and per-workspace side-page restoration inspect the right panel
    // (the Agents hub has no Ask Dew quick-access panel, so Ask Dew always closes on entry there).
    if to.isAgents {
      if app.rightPanel.isShowingOrOpening, app.rightPanel.sideViewType == .assistant {
        app.rightPanel.showing = false
        AppExtras.appChat?.askDewPanelCollapsed(in: app)
      } else if app.rightPanel.extensionReturnsToAssistant {
        app.rightPanel.collapseAssistantReturn()
        AppExtras.appChat?.askDewPanelCollapsed(in: app)
      }
    }
    app.autoCollapseAskDewIfNeeded()
  }

  func didSwitchWorkspace(from: Workspace?, to: Workspace) {
    SwitchCost.count("switch")
    SwitchCost.untilEndOfTurn("switch.turn")
    SwitchCost.measure("switch.effects") { didSwitchWorkspaceEffects(from: from, to: to) }
  }

  private func didSwitchWorkspaceEffects(from: Workspace?, to: Workspace) {
    if to.secondaryTab == nil, app.rightPanel.sideViewType == .sideWebView, app.rightPanel.isShowingOrOpening {
      app.rightPanel.showing = false
    }
    if app.workspaceRow.isOn {
      // The real sidebar and its row show the switch (not the switcher HUD), unless they're out already.
      if !app.layout.showLeftPanel || app.workspaceRow.isVisible { app.workspaceRow.requestSwitchFeedback() }
    } else if !app.layout.showLeftPanel {
      app.sidebar.flashTask?.cancel()
      app.sidebar.flashWorkspaceSwitcher = true
      app.sidebar.flashTask = Task { @MainActor [weak app] in
        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        app?.sidebar.flashWorkspaceSwitcher = false
      }
    }
    app.refreshDisplayedTabs(immediately: true)
    app.updateNotificationMuting()
    // Into incognito: a voice question for Dew Agent being recorded is dropped. Ask Dew open: the new workspace's quick
    // access is entered; none in the hub.
    AppExtras.appChat?.workspaceSwitched(in: app)
  }

  /// Into the hub after a while away, before the switch: New chat in its middle (`selectHubNewChat`).
  func hubEnteredAfterAway(_ hub: Workspace) { AppExtras.appChat?.hubEnteredAfterAway(hub, in: app) }

  /// `ActionEffects` requirement (sidebar drops outside the window): a method with an extra defaulted parameter would not
  /// witness it, and the protocol's no-op default would run instead.
  func openMiniWindows(for tabs: [BrowserTab]) { openMiniWindows(for: tabs, external: false) }

  /// - Parameter external: links opened from another app: the mini-window shows "Open in
  ///   <workspace>" instead of the window controls.
  func openMiniWindows(for tabs: [BrowserTab], external: Bool) {
    for (i, tab) in tabs.enumerated() { miniWindows.open(tab: tab, app: app, index: i, external: external) }
    if !external, !tabs.isEmpty { app.actions.hints.signal(.pagePoppedOut) }
    app.refreshDisplayedTabs(immediately: true)
  }

  /// The way out of a mini-window that brings its page back (pip.exit, "Open in", ⌥O, the sidebar's mini-window button
  /// and menu, the pane's "Bring back page"; not the close light or Done, `closeMiniWindow`, nor "Open subpage?"):
  /// the window closes, the page is shown in the main window (its workspace switched to) and the main window comes
  /// forward. Questions the page was asking there follow it.
  func returnFromMiniWindow(_ tab: BrowserTab) {
    guard miniWindows.isOpen(tab) else { return }
    // More windows: the page shows in the window that shows its workspace, else in the active one — a new one when
    // every browser window is closed (the mini-window kept the app running), so its questions have somewhere to go.
    let windows = app.services.windows!
    if windows.active?.isClosed != false { windows.showActiveWindow() }
    let target = tab.workspace.flatMap(windows.window(showing:)) ?? app.activeApp
    target.deferMainPaneUntilExternalLink = false
    app.deferMainPaneUntilExternalLink = false
    miniWindows.close(tabID: tab.id, handingPromptsTo: target.modals)
    app.actions.goToTab(tab)
    windows.showActiveWindow()
  }

  /// A link from another app that waited for setup to end (`AppDelegate.heldSignInLink`): one more page in the workspace
  /// `openLinkFromOtherApp` would pick (a rule's, else Junk drawer), at the top of its pages, and nothing else: no
  /// mini-window, not switched to, no window brought forward, no toast, no Junk drawer tip, and a redirect doesn't move
  /// it. The same address already open there stays as it is.
  func addLinkFromOtherAppQuietly(_ url: URL) {
    let plan = OpenInWorkspaceUseCase.externalLinkPlan(for: url, in: app.library)
    let target = plan.targetWorkspace ?? app.actions.ensureQuick()
    guard target.openPage(at: url) == nil else { return }
    // Not the person's doing now: tips hear nothing of it (the tour after setup runs undisturbed).
    let tab = app.actions.hints.automated {
      app.actions.createTab(in: target, url: url, switchToTab: false, placement: .sectionEdge)
    }
    tab?.liveState.cameFromOtherApp = true
  }

  /// A link from another app (Dew as default browser), or an address picked in ⌥⌘N's bar (Air
  /// Traffic): the rule it follows picks the workspace (`OpenInWorkspaceUseCase.externalLinkPlan`;
  /// none: the preferred one, Junk drawer by default). A page already open there at that
  /// address is shown instead of a copy (another workspace picked for it gets one). It previews in a link's mini-window
  /// ("Keep in <workspace>") unless Settings › Pages & Links says otherwise; then it shows in the main window, with
  /// a toast to change where it went. The mini-window opens on `screen` (⌥⌘N's bar's), else on the display the link was
  /// clicked on (`LinkSourceDisplay`).
  func openLinkFromOtherApp(_ url: URL, screen: NSScreen? = nil) {
    let plan = OpenInWorkspaceUseCase.externalLinkPlan(for: url, in: app.library)
    let target = plan.targetWorkspace ?? app.actions.ensureQuick()
    let tab: BrowserTab
    // Check first for a tab pre-created before `MainWindowController` during cold launch (matched by original URL so
    // immediate redirects or rule-driven workspace moves still adopt the exact pre-created tab with zero duplication).
    let precreated = app.library.allTabs.first { $0.liveState.launchLinkOriginalURL == url }
    let launchScreen = precreated?.liveState.launchLinkScreen
    let alreadyOpen: BrowserTab?
    if let precreated {
      if miniWindows.isOpen(precreated) { LaunchMarks.mark("link.miniWindowAdopted") }
      let wasAlreadyOpen = precreated.liveState.launchLinkAlreadyOpen
      precreated.liveState.launchLinkOriginalURL = nil
      precreated.liveState.launchLinkAlreadyOpen = false
      precreated.liveState.launchLinkScreen = nil
      tab = precreated
      alreadyOpen = wasAlreadyOpen ? precreated : nil
    } else {
      // Not one popped out from the sidebar: its mini-window isn't a link's.
      let existing = target.openPage(at: url).flatMap { miniWindows.isOpen($0) && !miniWindows.isExternal($0) ? nil : $0 }
      alreadyOpen = existing
      if let existing {
        tab = existing
        // Another "#…" of the open page: it scrolls there.
        if url.fragment != nil, existing.url != url { app.runtime.navigate(existing, to: url) }
      } else {
        guard let made = app.actions.createTab(in: target, url: url, switchToTab: false, placement: .sectionEdge) else { return }
        tab = made
        // A redirect before its first load re-applies the rules (`externalLinkDidRedirect`).
        tab.liveState.openingFromExternalLink = true
        tab.liveState.cameFromOtherApp = true
      }
    }
    // Its display, decided once: where the link was opened (a cold launch's, as it arrived), or ⌥⌘N's bar's.
    let screen = plan.closePopOut ? screen : screen ?? launchScreen ?? LinkSourceDisplay.screen
    // A link that landed in Junk drawer (not one found already open there): its tip says links land there now.
    if alreadyOpen == nil, tab.workspace?.isQuick == true { app.actions.hints.signal(.linkArrivedInJunkDrawer) }
    if plan.closePopOut {
      // Opening in the main window: lift any cold-launch external-link main-pane hold immediately so this tab shows.
      app.deferMainPaneUntilExternalLink = false
      if miniWindows.isOpen(tab) {
        returnFromMiniWindow(tab)
      } else {
        app.actions.goToTab(tab)
      }
      // Dew isn't in front yet (the link came from another app), so the window's own bring-forward can't tell it's the
      // person's (`DesktopFollow.follows`): on another desktop, the person is taken there.
      app.services.windows?.showActiveWindow(followToDesktop: true)
      presentOpenedToast(for: tab, alreadyOpen: alreadyOpen != nil)
      AppActivation.activate()
    } else {
      if alreadyOpen == nil { startLinkPage(tab, screen: screen) }
      openLinkMiniWindow(for: tab, alreadyOpen: alreadyOpen != nil, screen: screen, ordersFront: false)
      miniWindows.bringForward(tabID: tab.id, fromOtherApp: true)
    }
  }

  /// A new link page starts loading before its mini-window is built (tens of ms of view building on the main thread,
  /// after which its browser would otherwise be made): its browser is made now, at the size the mini-window gives it
  /// (`AppServices.linkMiniWindowSize`), as a cold launch's link is (`AppDelegate`). The page's workspace is already
  /// picked, so its rules, its cookies (a separate-cookies workspace's profile) and a redirect's re-check
  /// (`openingFromExternalLink`) apply as before. Nothing when no mini-window would open for it.
  private func startLinkPage(_ tab: BrowserTab, screen: NSScreen?) {
    guard !app.requiresSignIn, app.onboarding == nil, !miniWindows.isOpen(tab), DewPage.canPopOut(tab.url),
          app.runtime.browser(for: tab) == nil, let screen = screen ?? MiniWindowRegistry.screenInUse else { return }
    app.services.linkMiniWindowSize = (tab.id, MiniWindowRegistry.initialSize(on: screen, defaults: app.defaults))
    defer { app.services.linkMiniWindowSize = nil }
    app.runtime.ensureBrowser(for: tab)
  }

  /// Each link from another app has a mini-window of its own. It opens on `screen` (a link's: the display it was
  /// clicked on, `LinkSourceDisplay`; nil, from "Change": the display in use) and the desktop showing there, on the first
  /// free spot of the cascade (`MiniWindowRegistry.freeOrigin`); the same link again brings its own forward.
  /// - Parameter ordersFront: false: the caller's `bringForward` brings one already open forward.
  private func openLinkMiniWindow(for tab: BrowserTab, alreadyOpen: Bool, screen: NSScreen? = nil, ordersFront: Bool = true) {
    // Resolved here, not in `open`: an open one asked for again moves to it, which a page popped out from the sidebar
    // doesn't.
    miniWindows.open(tab: tab, app: app, index: 0, external: true, alreadyOpen: alreadyOpen,
                     screen: screen ?? MiniWindowRegistry.screenInUse, ordersFront: ordersFront)
    app.refreshDisplayedTabs(immediately: true)
  }

  /// A link that skipped the mini-window: where it went, and "Change", which shows it in a link's mini-window with its
  /// "Keep in" list open (Remember included).
  private func presentOpenedToast(for tab: BrowserTab, alreadyOpen: Bool = false) {
    guard let ws = tab.workspace else { return }
    app.ensureOverlayLayer?(.toast)
    present(toast: ActionToast(title: "Opened in \(ws.titleWithIcon())", icon: "arrow.up.forward.app", primary: !tab.displayInSideView,
                               actionTitle: "Change", action: { [weak self, weak tab] in
      guard let self, let tab, tab.workspace != nil, !tab.liveState.pendingDeletion else { return }
      self.openLinkMiniWindow(for: tab, alreadyOpen: alreadyOpen)
      // At once: the list waits for its ⌄ to be in the new window (a Task's turn could still come before it).
      self.miniWindows.showWorkspaceList(tabID: tab.id)
    }))
  }

  /// Moves a link's page to its rule's workspace (no undo: where a link lands isn't an edit). On a workspace with other
  /// cookies it opens again there, signed in. Returns whether it moved, and whether it opened again.
  @discardableResult
  private func move(_ tab: BrowserTab, toRuleWorkspace workspace: Workspace) -> (moved: Bool, reloaded: Bool) {
    guard workspace !== tab.workspace else { return (false, false) }
    let reopened = app.actions.moveTab(tab, to: workspace, canUndo: false)
    if tab.workspace === workspace { app.actions.placeAtNewPageEdge(tab) }
    return (true, reopened)
  }

  /// Pages moved to another workspace: each one whose browser is in another cookie jar than its workspace's now opens
  /// again there, its picture from the old jar dropped (`TabRuntime.pageProfilesDidChange`, as for a page's own profile).
  func reopenInWorkspaceProfile(_ tabs: [BrowserTab]) -> Bool {
    !app.runtime.pageProfilesDidChange(tabs).isEmpty
  }

  /// An open page picked in ⌥⌘N's bar: shown in a mini-window on `screen` (the bar's), Dew brought forward with it.
  func openInMiniWindow(_ tab: BrowserTab, screen: NSScreen? = nil) {
    // An agent thread's chat stays in the hub (`DewPage.canPopOut`): picked there, it shows in the main window.
    guard DewPage.canPopOut(tab.url) || miniWindows.isOpen(tab) else {
      app.actions.goToTab(tab)
      app.services.windows?.showActiveWindow()
      return
    }
    miniWindows.open(tab: tab, app: app, index: 0, screen: screen, ordersFront: false)
    miniWindows.pickedInBar(tab)
    app.refreshDisplayedTabs(immediately: true)
    miniWindows.bringForward(tabID: tab.id)
  }

  /// The close light (the native close button in full screen, ⇧⌘W, and Done on a page it keeps: a pinned page, a
  /// favorite, a link's preview of a page already open): the window closes quietly and the
  /// page stays in its workspace, the main window left as it is; its cards (its pop-up, its questions) stay with it,
  /// unseen, until the page is shown again (`PageCards`). With no
  /// browser window open the page comes back the usual way (`returnFromMiniWindow`): the last mini-window closing would
  /// otherwise quit the app.
  func closeMiniWindow(_ tab: BrowserTab) {
    guard miniWindows.isOpen(tab) else { return }
    // Its address bar goes with it (handed to the main window it would edit a page not shown there).
    if let modals = app.commandSystem?.env.modals, case .lazySearch(let request) = modals.modal, request.tabID == tab.id { modals.dismiss() }
    let windows = app.services.windows!
    guard windows.active?.isClosed == false else { return returnFromMiniWindow(tab) }
    let target = tab.workspace.flatMap(windows.window(showing:)) ?? app.activeApp
    // The page comes back into a pane of that window by its own pane rules (a favorite over the main page, Dew Agent in the
    // side pane): its questions stay with it, shown there, not answered as at a pane leave.
    miniWindows.close(tabID: tab.id, handingPromptsTo: target.modals, showingPage: target.panesWouldShow(tab), backToOtherApp: true)
  }

  /// "Open in" › a workspace: with "Remember for <site>" on, a rule
  /// "contains <site>" sends the site's links there from now on (it replaces one for the same site);
  /// the page moves there and returns to the main window. A page that was already open stays where it was: a copy goes
  /// there and shows instead.
  func openInWorkspace(_ tab: BrowserTab, _ workspace: Workspace, remember: Bool) {
    // Not for a private page: rules are saved, and its site stays private. Never to Agents, the agents' hub
    // (not a waypoint's place; its row says "Go", not "Save and Go").
    if remember, tab.workspace?.isPrivate != true, !workspace.isAgents, let site = LinkRule.siteText(for: tab.url) {
      app.library.saveLinkRule(LinkRule(text: site, workspaceID: workspace.id))
      app.actions.hints.signal(.linkRuleSaved)
    }
    tab.liveState.openingFromExternalLink = false
    if workspace !== tab.workspace, miniWindows.showsAlreadyOpenPage(tab) {
      guard let url = tab.url,
            let copy = app.actions.createTab(in: workspace, url: url, switchToTab: false, placement: .sectionEdge) else { return }
      closeMiniWindow(tab)
      app.actions.goToTab(copy)
      app.services.windows?.showActiveWindow()
      return
    }
    if workspace !== tab.workspace { app.actions.moveTab(tab, to: workspace) }
    returnFromMiniWindow(tab)
  }

  /// A New Page opened by a click (the sidebar's New Page and New Side Page rows, the side home's button, the list's
  /// right-click New Page, a folder's or divider's New Page in Folder, `AppDelegate.newPage(_:)`) shows with its command
  /// bar in one frame, as ⌘T's does (`AppState.newPage(inSide:)`): its row in the list and the page in the pane are made now, in
  /// the click's turn, and the page left behind is hidden after that frame's commit. Before, the click's turn committed
  /// the card alone over the old page; the list's rebuild and the pane's refresh (`didActivate`, next turn) came a commit
  /// later, and the whole window changed again ~100 ms after the card. `DEW_NEWPAGE_OLD=1`: as before.
  func openCommandBarForNewPage(inSide: Bool) {
    if !inSide, app.presentationHold != nil {
      app.pendingNewPageCommandBar = true
      return
    }
    if !Self.newPageOld {
      app.dragController.tabList?.flushPendingRebuild()
      app.dragController.tabList?.layOutForNewPage()
      app.refreshDisplayedTabs(immediately: true, engineAfterCommit: true)
    } else {
      NewPageOldArm.holdPastCardCommit(app)
    }
    app.openCommandBar?(CommandBarRequest(mode: .newPage(inSide: inSide)))
  }

  /// `DEW_NEWPAGE_OLD=1` (read once): a New Page's click shows the card alone and leaves its row and the pane to the turn
  /// after the bar's first commit, as before (`NewPageOldArm` holds them past that commit). Flipped in process by the E2E
  /// test of both arms.
  static var newPageOld = ProcessInfo.processInfo.environment["DEW_NEWPAGE_OLD"] == "1"

  // MARK: TabRuntimeHost

  /// Where `tab`'s page asks things: its own list (`PageCards`), shown over the page wherever it is. With no page
  /// (Dew's own questions), this window's.
  func modals(for tab: BrowserTab?) -> ModalPresenter {
    tab.map { PageCards.presenter(for: $0.id) } ?? app.modals
  }

  /// Where a Peek opened from `source` shows: over the window showing it (a mini-window's, when popped out), as Peek
  /// blurs that window's page cards.
  func peekModals(for source: BrowserTab) -> ModalPresenter {
    miniWindows.modals(for: source.id) ?? app.modals
  }

  /// A question `browser` asked for `tab`: in its page's list (`modals(for:)`), or, asked by a Peek or a pop-up over one
  /// (`TabRuntime.isOverPeek`: a pop-up its page opened, an extension's window), in the Peek's, over it (in its page's it
  /// was under the Peek, out of sight and out of reach), going with what asked it (`ModalCards.askerGone`).
  func ask(_ modal: ModalPresenter.Modal, for tab: BrowserTab?, asking browser: (any BrowserHandle)?) {
    // A logins or cards list open on the page closes as its card shows: one question at a time, one Touch ID glyph.
    if let tab {
      app.passwords?.controller.hide(tabID: tab.id)
      app.passwords?.autofill?.controller.hide(tabID: tab.id)
    }
    guard let tab, let browser, app.runtime.isPeek(browser) || app.runtime.isOverPeek(browser) else {
      // Its id may be one a question asked over a Peek had (`ModalPresenter.forgetAskers`): this one is its page's.
      ModalPresenter.askedOverPeek[modal.id] = nil
      modals(for: tab).present(modal, for: tab?.id)
      return
    }
    ModalPresenter.askedOverPeek[modal.id] = ObjectIdentifier(browser)
    peekModals(for: tab).present(modal, for: tab.id)
  }

  func presentPopup(_ popup: any BrowserHandle, for source: BrowserTab) {
    // A page of its own for saved logins and addresses (`PasswordsSystem+Popups`), before its card draws its list.
    app.passwords?.popupPageID(for: popup, openerTabID: source.id)
    // A worker's page's popup becomes a page of its folder in Agents, behind (`inheritAgentThread`), not a card over the
    // person's page.
    if AppExtras.appChat?.adoptJobPopup(popup, from: source, in: app) == true { return }
    // A sign-in popup's DevTools is a window of its own, as Chrome's is for a pop-up window, however it's opened: docked,
    // it would squeeze the small card, and its Dock side menu would change every page's side. Cleared when the page
    // becomes a page (`TabRuntime.moveSignInPage`, `adoptPopup`).
    if !app.runtime.isPeek(popup) { popup.keepDevToolsInOwnWindow(true) }
    popupList(for: popup, source: source).present(.popup(popup, sourceTabID: source.id), for: source.id)
  }

  /// The list `popup` shows in for `source`: a Peek's, and what shows over a Peek (an extension's window, a pop-up its
  /// page opened: `TabRuntime.isOverPeek`), go in the Peek's; any other pop-up in its page's.
  private func popupList(for popup: any BrowserHandle, source: BrowserTab) -> ModalPresenter {
    app.runtime.isPeek(popup) || app.runtime.isOverPeek(popup) ? peekModals(for: source) : modals(for: source)
  }

  /// `popup` is the Peek its list for `source` draws now, on top or under a card over it (`ModalCards.drawnPeek(in:app:)`,
  /// the main window's and a mini-window's alike): shown again, it would go over that card.
  func peekIsDrawn(_ popup: any BrowserHandle, for source: BrowserTab) -> Bool {
    app.runtime.isPeek(popup) && ModalCards.drawnPeek(in: peekModals(for: source), app: app)?.handle === popup
  }

  /// `popup` is the card on top of the list it shows in for `source`: nothing to move.
  func popupIsOnTop(_ popup: any BrowserHandle, for source: BrowserTab) -> Bool {
    guard case .popup(let shown, let sourceID)? = popupList(for: popup, source: source).current else { return false }
    return shown === popup && sourceID == source.id
  }

  /// `popup` off this window's lists (its own, its mini-windows', the pages'), with the questions over it, unanswered
  /// (`ModalPresenter.withdrawPopup`).
  func withdrawPopup(_ popup: any BrowserHandle) -> [ModalPresenter.Modal] {
    app.modals.withdrawPopup(popup) + miniWindows.withdrawPopup(popup) + PageCards.withdrawPopup(popup)
  }

  /// An extension's popup window shown for `source` now (`TabRuntimeHost.movePopup`), its questions (`carrying`, and
  /// those over it here) over it again, asked as `source`'s now.
  func movePopup(_ popup: any BrowserHandle, to source: BrowserTab, carrying: [ModalPresenter.Modal] = []) {
    guard !popupIsOnTop(popup, for: source) else { return }
    let questions = carrying + withdrawPopup(popup)
    presentPopup(popup, for: source)
    let list = popupList(for: popup, source: source)
    for question in questions { list.present(question, for: source.id) }
    app.updateMouseShield()
  }

  /// The mini-window showing `tab` comes forward (`TabRuntimeHost.bringMiniWindowForward`): an extension's ask, so only
  /// with Dew active and the mini-window on the desktop showing (never Dew brought forward, or the person to its desktop).
  func bringMiniWindowForward(of tab: BrowserTab) {
    guard miniWindows.isOpen(tab), NSApp.isActive, miniWindows.window(for: tab.id)?.isOnActiveSpace == true else { return }
    miniWindows.bringForward(tabID: tab.id)
  }

  /// A Peek's page went full screen: it's kept as a proper subpage, as a ⌘-click makes one and as Keep as page does, a
  /// subpage of the page it was opened from (a favorite's: a page where its links go), and its full screen shows as that
  /// page's. A Peek in a mini-window does what ⌘-click's "Open subpage?" Yes does there, without asking: the
  /// mini-window folds back into the main window, the subpage opens there, and it goes full screen from there.
  func peekWentFullScreen(_ popup: any BrowserHandle, from source: BrowserTab) {
    let modals = peekModals(for: source)
    modals.dismissPopup(browserID: popup.id)
    @MainActor func keep(in window: AppState) {
      window.runtime.keepPeek(popup)
      window.refreshDisplayedTabs(immediately: true)
      window.updateMouseShield()
    }
    if modals !== app.modals {
      foldBackMiniWindow(of: source.id, source: source, then: keep(in:))
    } else {
      keep(in: app)
    }
  }

  /// ⌘-click's "Open subpage?" Yes in a mini-window, and a Peek's full screen there (`peekWentFullScreen`): the main
  /// window showing the page's workspace (the active one, shown again if it was closed) takes the mini-window's page
  /// back without showing it, and its questions; `open` opens the subpage in that window, which then comes forward; on
  /// another desktop, the person is taken there (`DesktopFollow`).
  private func foldBackMiniWindow(of tabID: UUID, source: BrowserTab?, then open: (AppState) -> Void) {
    let windows = app.services.windows!
    if windows.active?.isClosed != false { windows.showActiveWindow() }
    let target = source?.workspace.flatMap(windows.window(showing:)) ?? app.activeApp
    miniWindows.close(tabID: tabID, handingPromptsTo: target.modals, showingPage: false)
    open(target)
    windows.showActiveWindow(followToDesktop: true)
  }

  /// The mini-window in focus: the key one; behind another app (no key window), the one that was key last.
  var focusedMiniWindowTabID: UUID? {
    NSApp.keyWindow == nil ? miniWindows.lastKeyMiniWindowTabID : app.miniWindowTabID
  }

  /// The pop-up on top in the window in focus (this window, or one of its mini-windows).
  func popupInFront() -> (any BrowserHandle)? {
    guard case .popup(let handle, _)? = app.cards.presenter(focusedMiniWindow: focusedMiniWindowTabID).current else { return nil }
    return handle
  }

  /// The page whose popup is on top in the window in focus (this window, or one of its mini-windows).
  func pageWithPopupShown() -> BrowserTab? {
    guard case .popup(_, let sourceID)? = app.cards.presenter(focusedMiniWindow: focusedMiniWindowTabID).current else { return nil }
    return app.library.tab(withID: sourceID)
  }

  /// The page in the mini-window in focus.
  func pageInFocusedMiniWindow() -> BrowserTab? {
    focusedMiniWindowTabID.flatMap(app.library.tab(withID:))
  }

  /// The page in this window's focused pane, while the window is on screen (not in the Dock).
  func pageInFocusedWindow() -> BrowserTab? {
    guard app.window?.isVisible == true else { return nil }
    return app.focusedTab
  }

  func popupDidClose(_ popup: any BrowserHandle) {
    app.modals.dismissPopup(popup)
    miniWindows.dismissPopup(popup)
    PageCards.popupDidClose(popup)
    app.updateMouseShield()
  }

  func presentPictureInPictureWindow(_ browser: any BrowserHandle, for source: BrowserTab?) {
    // A running job's unseen page doesn't float a window over the person's screen.
    if let source, turnedDownForJob(source, "picture-in-picture window") { browser.close(force: true); return }
    PictureInPictureWindowController.show(browser)
  }

  /// A link from another app that redirected before its first load goes as
  /// if it were a link to where it ended: to the workspace of that site's rule (none: it stays), and out of
  /// the mini-window when previews skip links with a rule.
  func externalLinkDidRedirect(_ tab: BrowserTab) {
    guard tab.workspace != nil, let match = app.library.linkRule(for: tab.url) else { return }
    let (moved, reloaded) = move(tab, toRuleWorkspace: match.workspace)
    // Opened again in the other cookies: still the link's first load, so a further redirect follows the rules too.
    if reloaded { tab.liveState.openingFromExternalLink = true }
    if miniWindows.isOpen(tab) {
      guard !app.library.linkPreviewMode.previews(hasRule: true) else { return }
      returnFromMiniWindow(tab)
      presentOpenedToast(for: tab)
    } else if moved {
      app.actions.goToTab(tab, userInitiated: false)
      presentOpenedToast(for: tab)
    }
  }

  /// A click on a page in a link's mini-window took it to another site: "Keep in" follows the rule of the address
  /// clicked, so the page moves to that rule's workspace; one with no rule changes nothing, and the
  /// mini-window stays open whatever previews say.
  func miniWindowPageDidNavigate(_ tab: BrowserTab, clicked: URL) {
    // A page that was already open isn't the link's to move: a click in it stays, as in the main window.
    guard miniWindows.isExternal(tab), !miniWindows.showsAlreadyOpenPage(tab), tab.workspace?.isPrivate == false,
          let match = app.library.linkRule(for: clicked) else { return }
    move(tab, toRuleWorkspace: match.workspace)
  }

  /// Asked in the mini-window when it is the key window. Yes: the mini-window closes (the
  /// page stays in the sidebar, not switched to), the subpage opens as its switched-to child, and the main window
  /// becomes key.
  func confirmSubpage(from source: BrowserTab, decide: @escaping @MainActor (Bool) -> Void) -> Bool {
    let tabID = source.id
    guard let window = miniWindows.window(for: tabID), window.isKeyWindow, let prompt = miniWindows.prompt(for: tabID) else { return false }
    prompt.ask(ConfirmationRequest(
      title: "Open subpage?", message: "Minimize this mini-window to open link", icon: "pip.exit", flipsIcon: true,
      buttons: [
        .init(title: "Close popout & open subpage", style: .main) { [weak prompt] in prompt?.answer(true) },
        .init(title: "Cancel", style: .cancel) { [weak prompt] in prompt?.answer(false) },
      ])) { [weak self, weak source] open in
      guard open, let self else { decide(false); return }
      self.foldBackMiniWindow(of: tabID, source: source) { _ in decide(true) }
    }
    return true
  }

  func present(jsDialog: any JSDialogRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) -> Bool {
    // A page's "Leave site?" for a reload or a navigation (one Dew's own action asked for is held for its question,
    // `TabRuntime.askBeforeLeaving`): its card over the page. A job's page leaves: its work doesn't wait on it.
    if jsDialog.kind == .beforeUnload {
      // Nor while Dew quits or opens another account's data (it never waits on a page then). An agent's navigation
      // doesn't come here (`AgentNavigations`).
      if (NSApp.delegate as? AppDelegate)?.leavesPagesWithoutAsking == true || tab.map(leavesWithoutAsking) == true {
        jsDialog.respond(accept: true, text: nil)
        return true
      }
      ask(.jsDialog(jsDialog, tabTitle: nil), for: tab, asking: browser)
      return true
    }
    // A job's worker's page, behind: nothing of it pops up over the person's page.
    if let tab, turnedDownForJob(tab, "dialog") { jsDialog.respond(accept: false, text: nil); return true }
    ask(.jsDialog(jsDialog, tabTitle: tab?.overriddenTitle ?? jsDialog.origin?.host()), for: tab, asking: browser)
    return true
  }

  /// Watched for their answer (`WatchedPrompt`): `dew dialog ask` waits for the person's.
  func present(permission: any PermissionRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    let modal = ModalPresenter.Modal.permission(WatchedPermissionRequest(permission), tabTitle: tab?.titleForTabRow)
    // A job's worker's page, behind: held for the person, a card at the top right says the job needs them
    // (`NeedsYou`); nothing pops up over the person's page.
    if let tab, needsYou.hold(modal, for: tab) { return }
    // Only to send notifications: never held for the person nor turned down; it waits on the page's own card for when
    // they go there (`onlyAsksToNotify`). Its worker carries on, told so.
    if let tab, modal.onlyAsksToNotify {
      AppExtras.appChat?.leftNotificationAsk(modal, on: tab, in: app)
    } else if let tab, turnedDownForJob(tab, "ask for " + permission.kinds.map(\.rawValue).sorted().joined(separator: " and ")) {
      // A kind it doesn't hold is turned down without a word (Dew's uncounted no).
      permission.dismissUnseen()
      return
    }
    ask(modal, for: tab, asking: browser)
  }

  /// - Parameter extensionPage: asked by an extension's page Dew shows itself (its popup, its side panel), not by `tab`'s:
  ///   the card is on `tab`, the page it acts on, and goes with the extension's page when it closes
  ///   (`ExtensionsSystem.extensionPageClosed`, `ModalCards.askerGone`).
  func present(mediaCapture: any MediaCaptureRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil,
               extensionPage: (any BrowserHandle)? = nil) {
    let watched = WatchedMediaCaptureRequest(mediaCapture)
    watched.picker = screenSharePicker(for: mediaCapture, askedBy: tab)
    let isPrivate = tab.map { app.runtime.isPrivate($0) } ?? false
    // Its lasting answer ("Always allow", "Never allow") is the site's row (the extension's for an extension's page): every
    // workspace's profile gets it, and it syncs. A private page's stays with it.
    if !isPrivate, (browser ?? extensionPage)?.profile.isIncognito != true {
      let site = mediaCapture.site
      watched.lasting = { [weak app] allowed, kinds in app?.runtime.keepMediaAnswer(allowed: allowed, kinds: kinds, site: site) }
    }
    let modal = ModalPresenter.Modal.mediaCapture(watched, tabTitle: tab?.titleForTabRow, isPrivate: isPrivate)
    if let tab, needsYou.hold(modal, for: tab) { return }
    if let tab, turnedDownForJob(tab, "ask for the camera or microphone") { mediaCapture.respond(allowed: [], remember: false); return }
    ask(modal, for: tab, asking: browser)
    if let extensionPage { ModalPresenter.askedOverPeek[modal.id] = ObjectIdentifier(extensionPage) }
  }

  /// A screen share's picker (`MediaCaptureRequest.screenShare`): the open Chromium pages that can be shown, the asking
  /// page's workspace first, in the sidebar's order. Only live pages (a freed or unloaded one would have to load first),
  /// in the asking page's kind of profile (a private page shares private pages, a regular one regular pages), not
  /// Dew's own pages nor favorites.
  func screenSharePicker(for request: any MediaCaptureRequest, askedBy tab: BrowserTab?) -> ScreenSharePicker? {
    guard let options = request.screenShare else { return nil }
    let runtime = app.runtime
    let askingIsPrivate = tab.map { runtime.isPrivate($0) } ?? false
    var seen = Set<UUID>()
    let ordered = ((tab?.workspace?.tabs ?? []) + app.library.allTabs).filter { seen.insert($0.id).inserted }
    let pages = ordered.compactMap { page -> ScreenSharePicker.Page? in
      guard let handle = runtime.browser(for: page), handle.pageEngine == .chromium, !handle.state.isDiscarded,
            !page.isFavorite, runtime.isPrivate(page) == askingIsPrivate,
            page.id == tab?.id || !BrowserTab.isInternal(page.url) else { return nil }
      return ScreenSharePicker.Page(id: page.id, browser: handle.id, title: page.titleForTabRow, host: PromptCopy.host(page.url),
                                    isAskingPage: page.id == tab?.id)
    }
    return ScreenSharePicker(options: options, candidates: pages)
  }

  func present(httpAuth: any HTTPAuthRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    // The worker hands a site's sign-in to the person, who answers it with the page in front.
    if let tab, turnedDownForJob(tab, "sign-in box", personSignsIn: true) {
      httpAuth.respond(username: nil, password: nil)
      return
    }
    ask(.httpAuth(httpAuth), for: tab, asking: browser)
  }

  /// The page's site permission and camera questions go with the document that asked (a reload, a link, its browser
  /// closed): Chromium no longer waits on them, and a card left up answered nothing. Not while a pop-up of the page is up
  /// (`ModalPresenter.endPageQuestions`: its questions are the pop-up's).
  func pageQuestionsEnded(of tab: BrowserTab) {
    // A held question first, wherever it is now (the list, or its page's window): Dew's uncounted no.
    needsYou.pageEnded(tab.id)
    PageCards.existingPresenter(for: tab.id)?.endPageQuestions()
  }
  func present(externalProtocol: any ExternalProtocolRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    if let tab, turnedDownForJob(tab, "link to open another app") { externalProtocol.respond(open: false, remember: false); return }
    ask(.externalProtocol(externalProtocol), for: tab, asking: browser)
  }

  /// The app's needs-you list (`NeedsYou`).
  var needsYou: NeedsYou { app.services.needsYou }

  /// A running job's worker's page that no window shows: what it asks is
  /// turned down instead of popping up over the person's page, and the worker that opened it is told what (`what`).
  /// Not the kinds `NeedsYou` holds for the person (`present(permission:)` and co. ask it first).
  func turnedDownForJob(_ tab: BrowserTab, _ what: String, personSignsIn: Bool = false) -> Bool {
    AppExtras.appChat?.turnedDownForJob(tab, what, personSignsIn: personSignsIn, in: app) ?? false
  }

  /// A device chooser stays up while its page asks: Chromium closing it (the page went away) takes it down, from
  /// whichever window's questions it is in then (`ModalPresenter.present`).
  func present(deviceChooser: any DeviceChooserRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    if let tab, turnedDownForJob(tab, "ask for a device") { deviceChooser.cancel(); return }
    ask(.deviceChooser(deviceChooser), for: tab, asking: browser)
  }

  func present(fileAccess: any FileAccessQuestion, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    if let tab, turnedDownForJob(tab, "ask for the person's files") { fileAccess.respond(.dismiss); return }
    ask(.fileAccess(fileAccess), for: tab, asking: browser)
  }

  /// A fill picked in the list under a field asks for Touch ID in Dew's card over its page (`FillAsk`).
  func present(fillAsk: FillAsk, for tab: BrowserTab, asking browser: (any BrowserHandle)?) {
    ask(.fillAsk(fillAsk), for: tab, asking: browser)
  }

  /// A passkey card stays up while its page's request runs: Chromium closing it takes it down, from whichever window's
  /// questions it is in then (`ModalPresenter.present`).
  func present(passkey: any PasskeyRequest, for tab: BrowserTab?, asking browser: (any BrowserHandle)? = nil) {
    // Like a site's sign-in box: the worker hands it to the person, whose phone or key it needs.
    if let tab, turnedDownForJob(tab, "ask for a passkey", personSignsIn: true) {
      passkey.perform(.cancel)
      return
    }
    ask(.passkey(passkey), for: tab, asking: browser)
  }

  func present(fileChooser: any FileChooserRequest, for tab: BrowserTab?) {
    // Never a file panel for a page the person isn't looking at: it would put their files a click away from a site a worker
    // is on.
    if let tab, turnedDownForJob(tab, "file picker") { fileChooser.respond(urls: nil); return }
    switch fileChooser.mode {
    case .save:
      let panel = NSSavePanel()
      panel.title = fileChooser.title
      panel.nameFieldStringValue = (fileChooser.defaultPath as NSString).lastPathComponent
      panel.begin { response in
        MainActor.assumeIsolated { fileChooser.respond(urls: response == .OK ? panel.url.map { [$0] } : nil) }
      }
    default:
      let panel = NSOpenPanel()
      panel.title = fileChooser.title
      panel.canChooseDirectories = fileChooser.mode == .openFolder
      panel.canChooseFiles = fileChooser.mode != .openFolder
      panel.allowsMultipleSelection = fileChooser.mode == .openMultiple
      panel.level = .floating
      panel.begin { response in
        MainActor.assumeIsolated { fileChooser.respond(urls: response == .OK ? panel.urls : nil) }
      }
    }
  }

  func handleKeyEvent(_ event: NSEvent, from tab: BrowserTab?, isPreDispatch: Bool) -> Bool {
    if app.handleHTMLFullscreenKey(event, from: tab) { return true }
    // Address and card suggestions take ↑ ↓ ⏎ ⎋ from the person's own key presses, before the page sees them.
    if isPreDispatch, let tab, app.passwords?.autofill?.handleKey(event, tabID: tab.id) == true { return true }
    return app.keyEventHandler?(event, isPreDispatch) ?? false
  }

  /// The "Choose download folder" panel, shown without blocking (a modal panel would stall Chromium's message pump).
  func chooseDownloadFolder(for suggestedFilename: String, completion: @escaping @MainActor (URL?) -> Void) {
    let panel = DownloadFolderPanel.make(message: "Choose download folder", directory: nil)
    AppActivation.activate()
    panel.begin { response in
      MainActor.assumeIsolated { completion(response == .OK ? panel.url : nil) }
    }
  }

  func downloadStarted(_ item: any DownloadItem) {
    let entry = app.downloads.start(item)
    let source = item.originatingBrowser.flatMap(app.runtime.downloadSource)
    // Counted when the page it came from is known and isn't private (the page, its browser or its popup: the same
    // answer that keeps it from Dew Agent), whichever workspace is in front by now.
    if let source, !source.dewAgentIsOff { Analytics.capture(.downloadStarted) }
    // Tidy Downloads names the file from its page as it is now (the page may move on before the file is complete). A
    // download no page is known for counts as private: nothing of it goes to Dew Agent.
    if let (tab, off) = source {
      entry.dewAgentIsOff = off
      // A page that is the download itself (a new page that turned into it) says nothing more than the file's name.
      if tab.url != item.url {
        entry.source.pageTitle = tab.title
        entry.source.pageURL = tab.url
      }
      // The link or button a person clicked on that page just before: read in Dew's isolated world, only after a real
      // click on the page's view in the last 10 s (a download a script or redirect starts after that click still gets
      // its text; one with no click gets none), only while Rename downloads is on.
      // A clear name isn't renamed: the page isn't read at all.
      if !off { AppExtras.downloadRename?.downloadStarted(entry, item: item, from: tab, in: app) }
    }
    app.toasts.post(Toast(id: "download.\(item.id)", title: "Downloading…", text: entry.filename, icon: "arrow.down.circle.fill",
                          iconColorRole: .accent, sticky: true, showsDismissButton: true, progress: 0))
  }

  func downloadUpdated(_ item: any DownloadItem) {
    guard let entry = app.downloads.entry(for: item) else { return }
    let wasFlagged = entry.danger != .none
    entry.update(from: item)
    app.downloads.refreshGlyph()
    let id = "download.\(item.id)"
    if wasFlagged, entry.danger == .none {
      app.toasts.dismiss(id: id + ".danger")
    }
    switch item.state {
    case .inProgress, .paused:
      if entry.danger != .none {
        endDownloadProgress(toastID: id)
        if !wasFlagged { downloadFlagged(entry, toastID: id) }
      } else {
        showDownloadProgress(entry, toastID: id)
      }
    case .completed:
      endDownloadProgress(toastID: id)
      app.toasts.dismiss(id: id)
      let isPDF = item.mimeType == "application/pdf" || item.suggestedFilename.lowercased().hasSuffix(".pdf")
      app.toasts.post(Toast(id: id + ".done", title: "Download complete!", text: entry.filename, icon: "arrow.down.circle.fill",
                            iconColorRole: .success,
                            action: Toast.Action(title: isPDF ? "Open PDF" : "Show in Finder") { [weak self, weak entry] in
        if let entry { if isPDF { self?.open(entry, isPDF: true) } else { self?.reveal(entry) } }
      }))
      if !entry.tidyAsked {
        entry.tidyAsked = true
        AppExtras.downloadRename?.downloadFinished(entry, in: app)
      }
    case .failed, .cancelled:
      endDownloadProgress(toastID: id)
      app.toasts.dismiss(id: id)
      app.toasts.dismiss(id: id + ".danger")
      if case .failed = item.state {
        app.toasts.post(Toast(id: id + ".failed", title: "Can’t download file…", text: entry.filename, icon: "rays", iconColorRole: .failure))
      }
    }
  }

  // MARK: Download toast progress

  /// A download's toast takes at most 4 progress updates a second: the engine
  /// reports every received chunk, many a frame on a fast link, and each write changed the toast stack. A tick within
  /// 250 ms of the last write waits for one trailing write at the end of that interval, which shows the progress as it is
  /// then, so a paused or stalled download shows its last progress. Completion, failure and a Safe Browsing flag go
  /// through at once (`endDownloadProgress`). `DEW_TOASTS_IN_ROOT=1` writes every tick, as before.
  static let downloadToastInterval: Duration = .milliseconds(250)
  /// Progress writes to download toasts (perf harness).
  static var downloadToastWrites = 0

  private struct DownloadToastThrottle {
    var lastWrite: ContinuousClock.Instant?
    var trailing: ScheduledWork?
  }

  private var downloadToastThrottles: [Toast.ID: DownloadToastThrottle] = [:]

  private func showDownloadProgress(_ entry: DownloadEntry, toastID id: Toast.ID) {
    if AppState.toastsInRoot {
      writeDownloadProgress(entry, toastID: id)
      return
    }
    let now = ContinuousClock.now
    var throttle = downloadToastThrottles[id] ?? DownloadToastThrottle()
    if let last = throttle.lastWrite, now - last < Self.downloadToastInterval {
      // The trailing write reads the entry's progress when it runs: later ticks in the interval have nothing to add.
      guard throttle.trailing == nil else { return }
      throttle.trailing = app.scheduler.schedule(after: Self.downloadToastInterval - (now - last)) { [weak self, weak entry] in
        guard let self else { return }
        self.downloadToastThrottles[id]?.trailing = nil
        self.downloadToastThrottles[id]?.lastWrite = ContinuousClock.now
        guard let entry, entry.isActive, entry.danger == .none else { return }
        self.writeDownloadProgress(entry, toastID: id)
      }
      downloadToastThrottles[id] = throttle
      return
    }
    // A trailing write the main actor ran late is overtaken by this one: it would write again within the interval.
    throttle.trailing?.cancel()
    throttle.trailing = nil
    throttle.lastWrite = now
    downloadToastThrottles[id] = throttle
    writeDownloadProgress(entry, toastID: id)
  }

  private func writeDownloadProgress(_ entry: DownloadEntry, toastID id: Toast.ID) {
    let progress = entry.progress
    // An unchanged progress (a paused download's ticks) leaves the stack alone.
    guard app.toasts.toasts.first(where: { $0.id == id }).map({ $0.progress != progress }) == true else { return }
    Self.downloadToastWrites += 1
    app.toasts.update(id: id) { $0.progress = progress }
  }

  /// The download's toast is done with progress (finished, failed, canceled or flagged): no trailing write is left.
  private func endDownloadProgress(toastID id: Toast.ID) {
    downloadToastThrottles.removeValue(forKey: id)?.trailing?.cancel()
  }

  /// Opens a file in its default Mac app (a download's row); tests swap it so no app opens.
  var openFileInApp: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
  /// Shows a file in Finder (a download's magnifier); tests swap it so Finder stays put.
  var revealFileInFinder: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }

  /// Opens a finished download's file where it is now: a PDF in a page of the current workspace (and it
  /// keeps its name from then on), anything else in its default Mac app.
  func open(_ entry: DownloadEntry, isPDF: Bool) {
    guard let destination = entry.destination else { return }
    if isPDF, let ws = app.currentWorkspace {
      entry.openedInDew = true
      app.actions.createTab(in: ws, url: destination, switchToTab: true, parent: ws.primaryTab)
    } else {
      openFileInApp(destination)
    }
  }

  /// Shows a finished download's file in Finder, where it is now.
  func reveal(_ entry: DownloadEntry) {
    guard let destination = entry.destination else { return }
    revealFileInFinder(destination)
  }

  // MARK: Tidy Downloads (`DownloadExtras`)

  /// The renamed download's toast: in place of "Download complete!" when it's still up.
  func showTidied(_ entry: DownloadEntry) {
    guard let rename = entry.tidied else { return }
    let id = "download.\(entry.id)"
    let isPDF = rename.renamed.pathExtension.lowercased() == "pdf"
    app.toasts.dismiss(id: id + ".done")
    app.toasts.post(Toast(id: id + ".tidied", title: "Download renamed", text: entry.filename, struckText: rename.original.lastPathComponent,
                          icon: "arrow.down.circle.fill", iconColorRole: .success, showsDismissButton: true,
                          action: Toast.Action(title: "Undo", plain: true) { [weak self, weak entry] in
                            if let entry { self?.undoTidy(entry) }
                          },
                          secondaryAction: Toast.Action(title: isPDF ? "Open PDF" : "Show in Finder") { [weak self, weak entry] in
                            if let entry { if isPDF { self?.open(entry, isPDF: true) } else { self?.reveal(entry) } }
                          }))
  }

  /// Undo on the renamed download's toast or row: the file gets its first name back.
  func undoTidy(_ entry: DownloadEntry) {
    guard let rename = entry.tidied, let downloads = AppExtras.downloadRename, downloads.renames(in: app) else { return }
    app.toasts.dismiss(id: "download.\(entry.id).tidied")
    guard let url = downloads.undoRename(rename, in: app) else {
      entry.tidied = nil
      app.toasts.post(Toast(title: "Can’t undo the rename", text: "\(rename.renamed.lastPathComponent) has moved.", icon: "exclamationmark.triangle.fill",
                            iconColorRole: .failure))
      return
    }
    entry.tidied = nil
    entry.moved(to: url)
  }

  /// Keep on a flagged download (its warning toast or downloads row). Applied at once, warning toast included.
  func keepDownload(_ entry: DownloadEntry) {
    guard let item = entry.item, item.keepDangerous() else { return }
    downloadUpdated(item)
  }

  /// Safe Browsing flagged the download (Chrome holds the file): its "Downloading…" toast becomes a warning with Keep.
  /// Closing the toast leaves the file waiting in the downloads view (Keep or delete there); Chrome deletes a file
  /// nobody kept when the app quits.
  private func downloadFlagged(_ entry: DownloadEntry, toastID id: String) {
    app.toasts.dismiss(id: id)
    let title = entry.danger == .uncommon ? "This file isn’t commonly downloaded" : "This file may be harmful"
    app.toasts.post(Toast(id: id + ".danger", title: title, text: entry.filename, icon: "exclamationmark.triangle.fill",
                          iconColorRole: .failure, sticky: true, showsDismissButton: true,
                          action: Toast.Action(title: "Keep") { [weak self, weak entry] in
                            if let entry { self?.keepDownload(entry) }
                          }))
  }

  func linkHovered(_ url: URL?, in tab: BrowserTab?) {}
}

extension AppState {
  /// Keyboard pipeline hook (the command system installs it).
  var keyEventHandler: (@MainActor (NSEvent, Bool) -> Bool)? {
    get { keyHandlerBox.handler }
    set { keyHandlerBox.handler = newValue }
  }
}

@MainActor
final class KeyHandlerBox {
  var handler: (@MainActor (NSEvent, Bool) -> Bool)?
}

/// `DEW_NEWPAGE_OLD=1`'s New Page click (the A/B arm of the E2E test and of timing runs), held to what it was on the
/// Macs it was measured on: the card committed alone, the list's rows and the pane a commit later. Left to the next
/// main-queue turn, the rest raced the card's commit, and on an idle test Mac it came before it (all 8 old-arm clicks
/// of a run then looked like the new arm's, 2026-11-20), so the test couldn't tell the arms apart. Here the row pass
/// and the pane refresh wait for the commit that first shows the bar's field, then run on the next turn. Nothing else
/// uses it.
@MainActor
enum NewPageOldArm {
  /// Between the old arm's click and the commit that shows its bar.
  private(set) static var holding = false
  private static var refreshAsked = false

  static func holdPastCardCommit(_ app: AppState) {
    guard !holding else { return }
    holding = true
    refreshAsked = false
    let started = CACurrentMediaTime()
    // After Core Animation's own commit observer (2_000_000), before the E2E probe's (2_000_100).
    let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
    final class Box: @unchecked Sendable { var observer: CFRunLoopObserver? }
    let box = Box()
    box.observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 2_000_001) { [weak app] _, _ in
      MainActor.assumeIsolated {
        let field = CommandBarFieldRegistry.field
        let shown = field.map { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor } ?? false
        guard shown || CACurrentMediaTime() - started > 1 else { return }
        if let observer = box.observer { CFRunLoopObserverInvalidate(observer) }
        box.observer = nil
        holding = false
        let refresh = refreshAsked
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            app?.dragController.tabList?.flushPendingRebuild()
            if refresh { app?.refreshDisplayedTabs(immediately: true) }
          }
        }
      }
    }
    if let observer = box.observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
  }

  /// A displayed-pages refresh asked for while held: it runs when the hold ends.
  static func holdsRefresh() -> Bool {
    guard holding else { return false }
    refreshAsked = true
    return true
  }
}
