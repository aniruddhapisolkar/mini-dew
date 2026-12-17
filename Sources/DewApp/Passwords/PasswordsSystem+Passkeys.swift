import AppKit
import DewCore
import LocalAuthentication

/// Dew's own passkeys (docs/passkeys-dew-store.md): kept in the Keychain beside the logins, answered as this Mac's
/// passkey authenticator (Chromium patch 0067). Chromium checks the site and shows the steps in Dew's passkey card
/// (patch 0029); this asks for Touch ID before every save and sign-in, and puts a page's autofill passkeys in Dew's
/// list under its sign-in field.
extension PasswordsSystem {
  func makePasskeyService() -> PasskeyService {
    // Only E2E runs skip Touch ID: a copy with another bundle id (a copy for trying a build) keeps its in-memory store but
    // asks as a release build does, so it shows what users get.
    let sheet: any PasskeyVerifying = TestLaunch.isE2E() ? AllowingPasskeyVerifier() : LocalPasskeyVerifier()
    // Touch ID in Dew's passkey card when the card that handed the request on is still up for its page; else the sheet.
    let verifier = CardPasskeyVerifier(sheet: sheet, cards: passkeyCards)
    let service = PasskeyService(authenticator: PasskeyAuthenticator(store: passkeyStore), verifier: verifier)
    service.onSaved = { [weak self] _ in self?.passkeysDidChange() }
    service.onAnswer = { [weak self] rpID, browser, status in self?.passkeyCards.answered(rpID: rpID, browser: browser, status: status) }
    passkeyCards.canAskInCard = { [weak self] in
      guard let self else { return false }
      return self.passkeyStoreActive && self.authenticator.canUseEmbeddedTouchID
    }
    return service
  }

  /// The engine answers sites' WebAuthn with Dew's store (nothing changes on an engine without patch 0067).
  func installPasskeyStore(engine: any BrowserEngine) {
    guard engine.supportsPasskeyStore else { return }
    engine.setPasskeyStore(passkeyService)
    passkeyStoreActive = true
  }

  // MARK: Autofill

  /// A tab's passkey autofill request (nil `passkeys`: it ended). Only Dew's own and Apple Passwords' are listed.
  func passkeyAutofill(tabID: UUID, passkeys: [PasskeySuggestion]?, otherDevice: Bool) {
    guard let passkeys else {
      controller.endPasskeyRequest(tabID: tabID)
      return
    }
    let offers = passkeys.filter { $0.source == .dew || $0.source == .icloud }.map {
      PasswordsController.PasskeyOffer(credentialID: $0.credentialID, rpID: $0.rpID, userName: $0.userName, displayName: $0.displayName,
                                       inDew: $0.source == .dew)
    }
    controller.setPasskeyRequest(tabID: tabID, passkeys: offers, otherDevice: otherDevice)
  }

  /// A passkey picked in the list: the page's request goes on with it, and Dew's store asks for Touch ID. `proof`: a
  /// touch on this passkey in the list was the yes, kept for that one sign-in (`PasskeyPreApprovals`), so the store
  /// takes it without a card.
  func usePasskey(_ passkey: PasswordsController.PasskeyOffer, tabID: UUID, proof: TouchProof? = nil) {
    let browser = browserForTab(tabID)
    var approval: UUID?
    if let browser, passkey.inDew, proof?.take() == true {
      approval = passkeyCards.approveFromList(rpID: passkey.rpID, browser: browser.id, account: passkey.userName)
    }
    guard browser?.selectPasskey(credentialID: passkey.credentialID) == true else {
      if let approval { passkeyCards.approvals.drop(owner: approval) }
      context.showToast(ToastRequest(title: "Couldn't sign in with the passkey", subtitle: "Reload the page and try again.",
                                     icon: "person.badge.key.fill", sentiment: .negative))
      return
    }
  }

  // MARK: Settings

  /// Every passkey of the open account, oldest first (none when the Keychain refuses): read once per
  /// `passkeysRevision`. Passkeys another Mac synced in show at the next unlock of Settings › Passwords.
  func allPasskeys() -> [Passkey] {
    let revision = passkeysRevision
    if let read = passkeysRead, read.revision == revision { return read.passkeys }
    let passkeys = (try? passkeyStore.passkeys()) ?? []
    passkeysRead = (revision, passkeys)
    return passkeys
  }

  /// Settings › Passwords' Delete Passkey (the list is behind Touch ID already), after its "Delete permanently".
  @discardableResult
  func deletePasskey(_ passkey: Passkey) -> Bool {
    do {
      try passkeyStore.delete(credentialID: passkey.credentialID)
    } catch {
      context.showToast(ToastRequest(title: "Couldn't delete the passkey", icon: "person.badge.key.fill", sentiment: .negative))
      return false
    }
    passkeysDidChange()
    return true
  }

  func passkeysDidChange() { passkeysRevision += 1 }
}

/// Touch ID, an Apple Watch or the Mac's password before a passkey is saved or used. Unlike password fills, a Mac that
/// can't verify the person doesn't pass silently: the passkey then says the person wasn't verified (UV 0).
struct LocalPasskeyVerifier: PasskeyVerifying {
  var canVerify: Bool {
    var error: NSError?
    return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
  }

  /// A canceled request (the page gave up, or Chromium canceled it) takes the Touch ID prompt down with it.
  func verify(reason: String) async -> Bool {
    let context = PromptContext()
    return await withTaskCancellationHandler {
      (try? await context.context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    } onCancel: {
      context.context.invalidate()
    }
  }

  /// LAContext's `invalidate` may be called from any thread.
  private final class PromptContext: @unchecked Sendable {
    let context = LAContext()
  }
}

/// Dew's passkey card asks for Touch ID itself (`PasskeyModal`), on a Mac where Touch ID can answer in Dew's view: its
/// first step's touch, kept for that one request (`PasskeyPreApprovals`), is the yes the store's question for it takes;
/// after a pick among several of Dew's passkeys, the store's question for that page and site is asked in the card. A
/// sign-in no card of Chromium's showed (a pick in the list under a field, or a request naming a passkey on this Mac,
/// which Chromium hands the store with no step) gets Dew's card of its own over the asking page (`StorePasskeyQuestion`).
/// Anything else (no Touch ID in Dew's view, a page Dew doesn't show, a create no card asked for) asks with `sheet`,
/// macOS's own. A touch in the card is the person verified, as the sheet's yes is (UV).
struct CardPasskeyVerifier: PasskeyVerifying {
  let sheet: any PasskeyVerifying
  let cards: PasskeyCardHandOffs

  var canVerify: Bool { sheet.canVerify }
  func verify(reason: String) async -> Bool { await sheet.verify(reason: reason) }

  func verify(_ verification: PasskeyVerification) async -> Bool {
    // The card's first step, or the list's row, was touched for exactly this request (page, site, kind, account): that
    // touch is the yes.
    switch cards.takeApproval(verification) {
    case .card(let card):
      card.approvalTaken()
      return true
    case .list:
      return true
    case nil:
      break
    }
    guard let card = cards.take(verification) else {
      if let asked = await cards.askInOwnCard(verification, sheet: sheet) { return asked }
      return await sheet.verify(verification)
    }
    // A request canceled during Touch ID (the page gave up, or Chromium canceled it) takes the card down with it.
    return await withTaskCancellationHandler {
      await card.askInCard(verification, sheet: sheet)
    } onCancel: {
      Task { @MainActor in card.cancelAsk() }
    }
  }
}

/// The passkey cards waiting for their request's Touch ID (`CardPasskeyVerifier`): each for one page, site and kind,
/// for a few seconds after the person's yes, until the store asks; then until the store answers.
@MainActor
final class PasskeyCardHandOffs {
  private struct Entry {
    weak var card: PasskeyModal?
    var rpID: String
    var browser: BrowserID
    var isCreate: Bool
    var at: Date
    var asked = false
  }
  private var entries: [Entry] = []
  /// First-step touches, each for one request (`PasskeyPreApprovals`), by the card that took it, or the list's.
  let approvals = PasskeyPreApprovals()
  private var approvers: [UUID: Weak] = [:]
  /// Touches on a passkey in the list under a field (`approveFromList`): no card goes with them.
  private var listApprovals: Set<UUID> = []
  /// Whose touch answered the store's question (`takeApproval`).
  enum Approver { case card(PasskeyModal), list }
  private final class Weak { weak var card: PasskeyModal?; init(_ card: PasskeyModal) { self.card = card } }
  /// How long after the yes the store's question may come.
  static let window: TimeInterval = 15
  /// Touch ID can answer in Dew's view now, with Dew's store answering pages: a sign-in no card showed asks in a card of
  /// its own.
  var canAskInCard: () -> Bool = { false }
  /// Shows Dew's passkey card for the store's own question over the page whose engine browser is the id (its page, or
  /// the Peek or pop-up it's in); false when no page Dew shows has it (the sheet asks instead).
  var presentQuestion: (StorePasskeyQuestion, BrowserID) -> Bool = { _, _ in false }

  /// A sign-in no card showed, asked in Dew's card of its own over its page (`StorePasskeyQuestion`): the card's touch,
  /// or the sheet from its Use Password, answers. nil when it can't ask there (no Touch ID in Dew's view, a create, a
  /// page Dew doesn't show): the caller asks with the sheet. A question the store stopped waiting for (the page gave
  /// up, or Chromium canceled it) takes the card down.
  func askInOwnCard(_ verification: PasskeyVerification, sheet: any PasskeyVerifying) async -> Bool? {
    guard !verification.isCreate, let browser = verification.browser, canAskInCard() else { return nil }
    let question = StorePasskeyQuestion(verification, sheet: sheet)
    guard presentQuestion(question, browser) else { return nil }
    return await withTaskCancellationHandler {
      await question.answer()
    } onCancel: {
      Task { @MainActor in question.close() }
    }
  }

  /// The card's own question (`StorePasskeyQuestion`) was answered yes in it: the store's answer to that page is the
  /// card's ("Signed in").
  func answering(_ card: PasskeyModal, rpID: String, browser: BrowserID) {
    remove(card)
    entries.append(Entry(card: card, rpID: rpID.lowercased(), browser: browser, isCreate: false, at: Date(), asked: true))
  }

  /// The card's first step was touched for this page's create or sign-in with `account`.
  func approve(_ card: PasskeyModal, rpID: String, browser: BrowserID, isCreate: Bool, account: String) {
    approvers[card.token] = Weak(card)
    approvals.approve(rpID: rpID, browser: browser, isCreate: isCreate, account: account, owner: card.token)
  }

  /// A touch on a passkey of Dew's in the list under a field, for that page's sign-in with `account` on `rpID`: the store's
  /// question for it takes the touch as its yes, once, within `PasskeyPreApprovals.lifetime`. Its owner, to drop it.
  @discardableResult
  func approveFromList(rpID: String, browser: BrowserID, account: String) -> UUID {
    let owner = UUID()
    // Earlier ones the store never took (expired, dropped) go.
    listApprovals = listApprovals.filter { approvals.holds(owner: $0) }
    listApprovals.insert(owner)
    approvals.approve(rpID: rpID, browser: browser, isCreate: false, account: account, owner: owner)
    return owner
  }

  /// The touch that answers this question, once (nil: none matches, or its card went): a card's first step, from then on
  /// the card the store's answer to that page shows in, or the list's.
  func takeApproval(_ verification: PasskeyVerification) -> Approver? {
    guard let owner = approvals.take(verification) else { return nil }
    if listApprovals.remove(owner) != nil { return .list }
    guard let card = approvers.removeValue(forKey: owner)?.card, let browser = verification.browser else { return nil }
    entries.append(Entry(card: card, rpID: verification.rpID, browser: browser, isCreate: verification.isCreate, at: Date(),
                         asked: true))
    return .card(card)
  }

  func add(_ card: PasskeyModal, rpID: String, browser: BrowserID, isCreate: Bool) {
    remove(card)
    entries.append(Entry(card: card, rpID: rpID.lowercased(), browser: browser, isCreate: isCreate, at: Date()))
  }

  /// The card went, or left its Touch ID step: its hand-off and any first-step approval go with it.
  func remove(_ card: PasskeyModal) {
    entries.removeAll { $0.card == nil || $0.card === card }
    approvals.drop(owner: card.token)
    approvers[card.token] = nil
  }

  /// The card waiting for this question: the same page, site and kind, asked within the window. Never for a question
  /// from another page: a card only ever answers its own request.
  func take(_ verification: PasskeyVerification) -> PasskeyModal? {
    let now = Date()
    entries.removeAll { $0.card == nil || (!$0.asked && now.timeIntervalSince($0.at) > Self.window) }
    guard let browser = verification.browser,
          let index = entries.firstIndex(where: {
            !$0.asked && $0.browser == browser && $0.rpID == verification.rpID && $0.isCreate == verification.isCreate
          }) else { return nil }
    entries[index].asked = true
    return entries[index].card
  }

  /// The store answered a page: the card that asked for it shows how it went.
  func answered(rpID: String, browser: BrowserID?, status: PasskeyService.Status) {
    guard let browser, let index = entries.firstIndex(where: { $0.asked && $0.browser == browser && $0.rpID == rpID.lowercased() }) else {
      return
    }
    let card = entries.remove(at: index).card
    card?.storeAnswered(ok: status == .ok)
  }
}

/// The store's question about a sign-in no card of Chromium's showed, as a request of Dew's passkey card (`PasskeyModal`):
/// the one-passkey sign-in step ("Sign in to github.com", "As octocat."), its Touch ID strip the Continue, Cancel the
/// only other way (Chromium already sent the request to the store; another way would need the site to ask again). The
/// card's touch, or the sheet from its Use Password, answers yes; Cancel, Esc and the card going answer no. A Continue
/// with no touch (Touch ID went away as the card showed) asks with `sheet` first: the card never says yes unverified.
@MainActor
final class StorePasskeyQuestion: PasskeyRequest {
  let state: PasskeyState
  var onChange: (@MainActor () -> Void)?
  var onClose: (@MainActor (_ succeeded: Bool) -> Void)?
  private(set) var isClosed = false
  var didSucceed: Bool { false }
  let browser: BrowserID?
  /// macOS's words for the sheet ("sign in to github.com as octocat").
  let reason: String
  /// The card's touch (or its sheet's yes) verified the person: its Continue answers yes.
  var verifiedInCard = false
  private let sheet: any PasskeyVerifying
  private var answered: Bool?
  private var waiting: CheckedContinuation<Bool, Never>?
  private var sheetTask: Task<Void, Never>?

  init(_ verification: PasskeyVerification, sheet: any PasskeyVerifying) {
    browser = verification.browser
    reason = verification.reason
    self.sheet = sheet
    // The one passkey's account, or no name when several of Dew's passkeys could answer.
    state = PasskeyState(step: .selectPriorityMechanism, rpID: verification.rpID,
                         mechanisms: [.init(kind: .credential, name: verification.account ?? "", source: "dew")], priorityMechanism: 0)
  }

  /// The person's answer (or no, once closed).
  func answer() async -> Bool {
    if let answered { return answered }
    return await withCheckedContinuation { waiting = $0 }
  }

  @discardableResult
  func perform(_ action: PasskeyAction) -> Bool {
    guard !isClosed else { return false }
    switch action {
    case .priorityConfirm:
      if verifiedInCard {
        finish(true)
      } else if sheetTask == nil {
        sheetTask = Task { @MainActor [weak self] in
          guard let self else { return }
          let ok = await self.sheet.verify(reason: self.reason)
          guard !Task.isCancelled else { return }
          self.finish(ok)
          // The card goes with the sheet's answer: the store says how it went in a card of Chromium's, as after the sheet.
          self.onClose?(false)
        }
      }
      return true
    case .cancel:
      finish(false)
      return true
    default:
      return false
    }
  }

  func enterPIN(_ pin: String) -> Bool { false }

  /// The store stopped waiting (the page gave up, or Chromium canceled the request): no, and the card goes.
  func close() {
    guard answered == nil else { return }
    finish(false)
    onClose?(false)
  }

  private func finish(_ ok: Bool) {
    guard answered == nil else { return }
    answered = ok
    isClosed = true
    sheetTask?.cancel()
    waiting?.resume(returning: ok)
    waiting = nil
  }
}

/// E2E runs: no Touch ID prompt.
struct AllowingPasskeyVerifier: PasskeyVerifying {
  var canVerify: Bool { true }
  func verify(reason: String) async -> Bool { true }
}
