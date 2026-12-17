import AppKit
import DewCore
import Observation

/// Address and card autofill on top of `AutofillController`, the password manager's sibling: it shares
/// `PasswordsSystem`'s gating (on only while Dew is the default password manager), its engine hooks, its account scope
/// and its Touch ID (`PasswordsSystem.authenticate`, `LAContext`). The suggestions list under address and card fields,
/// "Save address?" / "Save card?" prompts, the cards modals, and Settings › Passwords & AutoFill › Addresses and Cards.
/// No Touch ID for addresses; every card fill, copy or reveal asks for it.
///
/// `PasswordsSystem` owns it (`passwords.autofill`) and forwards the page script's messages, navigations and closes, so
/// it is rebuilt with the passwords on an account switch.
@MainActor
@Observable
final class AutofillSystem {
  @ObservationIgnored weak var passwords: PasswordsSystem?
  let controller: AutofillController
  /// When the person last pressed Tab in a tab's page (a field reached by keyboard may open the list).
  @ObservationIgnored private var lastPersonTab: [UUID: Date] = [:]

  /// An event of the person's (or the tests' posted one), not one `dew ui` sends (`WindowInput.isSending` / `isOwn`).
  static func isPersonEvent(_ event: NSEvent?) -> Bool {
    guard let event else { return !WindowInput.isSending }
    return !WindowInput.isSending && !WindowInput.isOwn(event)
  }

  var env: CommandEnvironment? { passwords?.env }

  /// `store`: nil = the Keychain, or an in-memory store wherever passwords use one (E2E, dev copies).
  init(passwords: PasswordsSystem, store: (any AutofillStore)? = nil, account: PasswordAccountScope? = nil) {
    self.passwords = passwords
    let store = store ?? (PasswordsSystem.usesTestStore ? InMemoryAutofillStore() : KeychainAutofillStore(accessGroup: SystemKeychain().accessGroup(DewKeychainGroup.shared), account: account))
    controller = AutofillController(store: store)
    // E2E fixtures and dev copies serve http on a loopback address; the shipped app asks for https.
    controller.treatsLoopbackAsSecure = PasswordsSystem.usesTestStore
    // Each payload goes privately to the exact registered frame via renderer IPC (verifying committed security origin
    // and document stream nonce — never via URL-matching JS evaluation that could hit opaque sandboxed siblings).
    controller.deliverToFrame = { [weak passwords] tabID, payload in
      guard let browser = passwords?.browserForTab(tabID) else { return }
      browser.dispatchAutofillPayloadJSON(AutofillPageScript.dispatchJSON(payload), token: payload.token,
                                          frameOrigin: payload.targetOrigin, pageOrigin: payload.pageOrigin ?? "")
    }
    controller.deliverToFrameConfirming = { [weak passwords] tabID, payload in
      guard let browser = passwords?.browserForTab(tabID) else { return AutofillPageScript.DispatchResult(accepted: false, wrote: false) }
      return await browser.dispatchAutofillPayloadConfirmingJSON(AutofillPageScript.dispatchJSON(payload),
                                                                 token: payload.token,
                                                                 frameOrigin: payload.targetOrigin,
                                                                 pageOrigin: payload.pageOrigin ?? "")
    }
    controller.mainFrameURL = { [weak passwords] tabID in passwords?.controller.mainFrameURL(tabID) }
    // The list opens only after the person's own click on the page or Tab in it.
    controller.lastPersonFocusInput = { [weak passwords, weak self] tabID in
      let uptime = ProcessInfo.processInfo.systemUptime
      let click = passwords?.browserForTab(tabID).flatMap { LinkClickModifiers.shared.personClickTime(in: $0.view) }
        .map { Date(timeIntervalSinceNow: $0 - uptime) }
      return [click, self?.lastPersonTab[tabID]].compactMap { $0 }.max()
    }
    // The logins' list asks the same: a touch picks only from a list the person opened.
    passwords.controller.lastPersonFocusInput = { [weak self] tabID in self?.controller.lastPersonFocusInput(tabID) }
    controller.otherListVisible = { [weak passwords] tabID in passwords?.controller.suggestions[tabID]?.visible == true }
    controller.onRowAction = { [weak self] tabID, action in self?.perform(action, tabID: tabID) }
    // A touch on the list's highlighted card: its proof is the yes, so the fill asks nothing more.
    controller.onTouchedRowAction = { [weak self] tabID, action, proof in self?.perform(action, tabID: tabID, proof: proof) }
    controller.onPendingSave = { [weak self] tabID, _ in self?.presentPrompt(.saveAddress(tabID: tabID), tabID: tabID) }
    controller.onPendingCardSave = { [weak self] tabID, _ in self?.presentPrompt(.saveCardDetails(tabID: tabID), tabID: tabID) }
  }

  // MARK: Engine events (from PasswordsSystem)

  func handleScriptMessage(name: String, body: String, origin: URL?, isMainFrame: Bool, tabID: UUID) -> Bool {
    guard name == AutofillPageScript.messageName else { return false }
    return controller.handle(name: name, body: body, origin: origin, isMainFrame: isMainFrame, tabID: tabID)
  }

  /// A key the person pressed in a tab's page (the engine's key events: real presses only, never page script or `dew key`):
  /// ↑ ↓ ⏎ ⎋ drive the list while it shows. True when the list took it.
  func handleKey(_ event: NSEvent, tabID: UUID) -> Bool {
    guard event.type == .keyDown, Self.isPersonEvent(event) else { return false }
    if event.keyCode == 48 { lastPersonTab[tabID] = Date() }
    guard controller.suggestions[tabID]?.visible == true,
          event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
    let key: AutofillController.Key
    switch event.keyCode {
    case 126: key = .up
    case 125: key = .down
    case 36, 76: key = .enter
    case 53: key = .escape
    default: return false
    }
    return controller.handleKey(tabID: tabID, key: key)
  }

  /// A key down in a window (the app's key monitor, before Dew's shortcuts): the list of the page holding the keyboard
  /// there takes ↑ ↓ ⏎ ⎋, as `handleKey`.
  func handleWindowKey(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, let responder = (event.window ?? NSApp.keyWindow)?.firstResponder as? NSView else { return false }
    func holds(_ tabID: UUID) -> Bool {
      guard let view = passwords?.browserForTab(tabID)?.view else { return false }
      return responder === view || responder.isDescendant(of: view)
    }
    for (tabID, suggestion) in controller.suggestions where suggestion.visible && holds(tabID) {
      return handleKey(event, tabID: tabID)
    }
    // No list there: a Tab still counts, for the field it moves to (here first: the engine may never see it).
    if event.keyCode == 48, Self.isPersonEvent(event), let context = passwords?.context,
       let tabID = [context.miniWindowTabID, context.primaryTabID, context.secondaryTabID].compactMap({ $0 }).first(where: holds) {
      lastPersonTab[tabID] = Date()
    }
    return false
  }

  /// Settings › Passwords & AutoFill "Fill cards and addresses with Dew": off, no card or address is offered or asked to
  /// be saved; a list showing goes, and so do the saves waiting for an answer, with their prompt (the controller drops
  /// them unanswered, so closing the prompt declines nothing). The script stays in pages, so turning it on works on
  /// pages already open.
  func setEnabled(_ on: Bool) {
    guard controller.isActive != on else { return }
    controller.isActive = on
    guard !on, let env else { return }
    switch env.modals.modal {
    case .some(.saveAddress), .some(.saveCardDetails): env.modals.dismiss()
    default: break
    }
  }

  func tabDidClose(_ tabID: UUID) {
    controller.tabDidClose(tabID)
    lastPersonTab[tabID] = nil
  }

  // MARK: Rows

  private func perform(_ action: AutofillController.RowAction, tabID: UUID, proof: TouchProof? = nil) {
    switch action {
    case .fill(let address):
      // Before the write: a fill that stops partway has still written to the page.
      passwords?.onPageFilled(tabID)
      do {
        try controller.fill(tabID: tabID, address: address)
      } catch {
        passwords?.context.showToast(ToastRequest(title: "No address form found", subtitle: "Click in the page's address field, then try again.",
                                                  icon: "house.fill", sentiment: .negative))
      }
    // A pick in the list: a touch on its row already said yes (`proof`); ⏎ or a click asks in Dew's card.
    case .fillCard(let card, let target):
      fill(card, tabID: tabID, target: target, proof: proof, inCard: proof == nil)
    case .manage(let kind):
      openSettings(kind)
    }
  }

  /// Touch ID / password, every time, then the card into the page's card form: the card field it was picked in
  /// (`target`, fixed before Touch ID; the tab's card field now when nil, for the cards modal's "Fill"). `proof`: a touch
  /// on this card in the list already verified the person (once: a used proof asks as usual). `inCard`: a pick in the
  /// list under a field or in the cards list, which asks for Touch ID in Dew's card where Touch ID can answer in Dew's view.
  func fill(_ card: SavedCard, tabID: UUID, target: AutofillController.FillTarget? = nil, proof: TouchProof? = nil,
            inCard: Bool = false) {
    guard let target = target ?? controller.cardFillTarget(tabID: tabID) else {
      passwords?.context.showToast(ToastRequest(title: "No card form found", subtitle: "Click in the page's card number field, then try again.",
                                                icon: "creditcard.fill", sentiment: .negative))
      return
    }
    Task { @MainActor in
      guard let passwords else { return }
      // A touch on this card in the list was the yes; else ask, in Dew's card where it can.
      let reason = "fill your \(card.displayName) on this page"
      var allowed = proof?.take() == true
      if !allowed, inCard, let asked = await passwords.askInCard(.card(card, reason: reason), tabID: tabID) {
        guard asked else { return }
        allowed = true
      }
      if !allowed { allowed = await passwords.authenticateFillOrCopy(reason: reason) }
      guard allowed else { return }
      passwords.onPageFilled(tabID)
      do {
        try await controller.fillAndConfirm(tabID: tabID, card: card, target: target)
        Analytics.capture(.cardFilled)
      } catch AutofillController.FillError.missingCard {
        passwords.context.showToast(ToastRequest(title: "Card not found", icon: "creditcard.fill", sentiment: .negative))
      } catch AutofillController.FillError.noMatchingValues {
        passwords.context.showToast(ToastRequest(title: "Nothing to fill", subtitle: "This card doesn't have the details this form asks for.",
                                                 icon: "creditcard.fill", sentiment: .default))
      } catch AutofillController.FillError.partialFill {
        passwords.context.showToast(ToastRequest(title: "Card fill stopped", subtitle: "The payment form changed while Dew was filling it.",
                                                 icon: "creditcard.fill", sentiment: .default))
      } catch {
        passwords.context.showToast(ToastRequest(title: "No card form found", subtitle: "Click in the page's card number field, then try again.",
                                                 icon: "creditcard.fill", sentiment: .negative))
      }
    }
  }

  /// Touch ID / password (in Dew's card where it can), then the card number, read only after the yes, on the clipboard.
  func copyNumber(_ card: SavedCard) {
    Task { @MainActor in
      let reason = "copy your \(card.displayName) number to your clipboard"
      guard let passwords, await passwords.authenticateCopy(.copyNumber(card, reason: reason)),
            let secret = try? controller.store.cardSecret(id: card.id) else { return }
      passwords.context.copySecretToPasteboard(secret.number)
      passwords.context.showToast(ToastRequest(title: "Card number copied", icon: "clipboard.fill", importance: .critical))
    }
  }

  func openSettings(_ kind: AutofillKind) {
    guard let env else { return }
    switch kind {
    case .address: env.autofillSection = .addresses
    case .card: env.autofillSection = .cards
    }
    env.modals.present(.accountPreferences(.passwordManager), keyboardShortcut: false)
  }

  // MARK: Save prompts

  /// As for passwords: right away for the key window's page(s); other tabs' prompts are dropped with their page.
  private func presentPrompt(_ modal: Modal, tabID: UUID) {
    guard let passwords, let env else { return }
    let context = passwords.context
    let keyWindowTabs = context.miniWindowTabID.map { [$0] } ?? [context.primaryTabID, context.secondaryTabID].compactMap { $0 }
    guard env.modals.modal == nil, keyWindowTabs.contains(tabID) else { return }
    env.modals.present(modal, keyboardShortcut: false)
  }

  /// "Save card" / "Not now" in "Save card?" (then the tab's address prompt, if it has one).
  func answerCardPrompt(tabID: UUID, save: Bool, nickname: String) {
    if save { confirmCardSave(tabID: tabID, nickname: nickname) } else { dismissCardSave(tabID: tabID) }
    env?.modals.dismiss()
    presentNextPrompt(tabID: tabID)
  }

  /// "Save address" / "Not now" in "Save address?" (then the tab's card prompt, if it has one).
  func answerAddressPrompt(tabID: UUID, save: Bool) {
    if save { confirmSave(tabID: tabID) } else { dismissSave(tabID: tabID) }
    env?.modals.dismiss()
    presentNextPrompt(tabID: tabID)
  }

  /// A save prompt left without an answer (Esc, a click outside, the command bar or Settings opened over it): the tab's
  /// card and address saves both go
  /// (`AutofillController.savePromptClosed`).
  func modalDismissing(_ modal: Modal) {
    switch modal {
    case .saveCardDetails(let tabID): controller.savePromptClosed(tabID: tabID, card: true)
    case .saveAddress(let tabID): controller.savePromptClosed(tabID: tabID, card: false)
    default: break
    }
  }

  /// A checkout sends its card and its address at once; one prompt shows at a time, the card's first. Once one is
  /// answered the tab's other one asks (before, the address was dropped: a modal was already up).
  private func presentNextPrompt(tabID: UUID) {
    if controller.pendingCardSaves[tabID] != nil {
      presentPrompt(.saveCardDetails(tabID: tabID), tabID: tabID)
    } else if controller.pendingSaves[tabID] != nil {
      presentPrompt(.saveAddress(tabID: tabID), tabID: tabID)
    }
  }

  func confirmCardSave(tabID: UUID, nickname: String) {
    do {
      try controller.confirmCardSave(tabID: tabID, nickname: nickname)
    } catch {
      passwords?.context.showToast(ToastRequest(title: "Couldn't save the card", subtitle: String(describing: error), icon: "creditcard.fill",
                                                sentiment: .negative))
    }
  }

  func dismissCardSave(tabID: UUID) { controller.dismissCardSave(tabID: tabID) }

  func confirmSave(tabID: UUID) {
    do {
      try controller.confirmSave(tabID: tabID)
    } catch {
      passwords?.context.showToast(ToastRequest(title: "Couldn't save the address", subtitle: String(describing: error), icon: "house.fill",
                                                sentiment: .negative))
    }
  }

  func dismissSave(tabID: UUID) { controller.dismissSave(tabID: tabID) }

  // MARK: Store edits (Settings)

  /// Saves an entry from Settings; returns the error to show, if any.
  func save(_ address: SavedAddress) -> String? {
    do {
      try controller.store.saveAddress(address)
      controller.storeDidChange()
      return nil
    } catch {
      return String(describing: error)
    }
  }

  func delete(_ address: SavedAddress) {
    try? controller.store.deleteAddress(id: address.id)
    controller.storeDidChange()
  }

  /// Saves a card from Settings or "Add a card"; returns the error to show, if any.
  func save(_ card: SavedCard, secret: CardSecret) -> String? {
    do {
      try controller.store.saveCard(card, secret: secret)
      controller.storeDidChange()
      return nil
    } catch {
      return String(describing: error)
    }
  }

  func delete(_ card: SavedCard) {
    try? controller.store.deleteCard(id: card.id)
    controller.storeDidChange()
  }
}
