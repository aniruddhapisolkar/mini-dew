import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import DewCore

/// The `PasskeyModalView` statics that shared code names (`ModalPresenter.present`: how long "Signed in" stays).
enum PasskeyModalView {
  /// How long "Signed in" / "Passkey saved" stays.
  static let doneDuration: Duration = .milliseconds(800)
}

/// `PasskeyModalView`: a site's passkey request with a phone (QR code) or a security key, shown as Dew's card over its
/// page instead of Chromium's dialog (Chromium patch 0029, in docs/engine-cef-patches). The card follows the request's
/// steps (`PasskeyCard`: each step's icon, title, line, content and buttons); Chromium closing the request takes it
/// down, after "Signed in" / "Passkey saved" for a moment when the page got its passkey (`ModalPresenter.present`).
/// Under the text, 8 pt apart: the step's content (the QR code, a spinner, the PIN fields, the accounts or ways), then
/// a PIN error in mild danger. ↑ / ↓ pick a row, Return takes it.
///
/// Touch ID in the card, on a Mac where Touch ID can answer in Dew's view (`TouchIDCardPart`: the glyph, Use password
/// under it):
/// - First step: Dew's save card, and the sign-in card for one of Dew's passkeys, show the glyph instead of Save /
///   Continue, with a sentence saying what the touch approves; the other ways and Cancel stay buttons. A touch (or the
///   sheet's yes) is approved for this page, site, kind and account only (`PasskeyPreApprovals`), then the card does
///   its Save / Continue, and the store's question for that request takes the approval once instead of asking again.
/// - A pick of one of Dew's passkeys among several: the card stays up when Chromium hands the request to Dew's store,
///   as its Touch ID step, and the store's question for this page and site is asked there (`CardPasskeyVerifier`).
/// - A sign-in no card of Chromium's showed (a pick in the list under a field, a request naming a passkey on this Mac):
///   the store's own question (`StorePasskeyQuestion`) shows as the one-passkey sign-in card, Cancel its only other
///   way, and its touch answers the store.
/// Either way the card holds itself past Chromium's close, then says "Passkey saved" / "Signed in" for a moment when the
/// store answered the page.
@MainActor
final class PasskeyModal: SizedModal {
  private let app: AppState
  private let request: any PasskeyRequest
  private let onDismiss: () -> Void
  private var state: PasskeyState
  private var succeeded: Bool
  private var localError: String?
  private var selected = 0
  private var host: ModalCardHost!
  private let content: Content
  private var monitor: Any?
  /// The Touch ID step: what it says, and the step Chromium was on when the person said yes.
  private struct TouchStep {
    var icon: String
    var title: String
    var text: String
    var isCreate: Bool
    var from: PasskeyState.Step
    /// The first step's touch was given: waiting for the store to take it and answer.
    var approved = false
    var done = false
  }
  private var touchStep: TouchStep?
  /// The first step's Touch ID: what the touch approves, and the card's yes it stands for.
  private struct FirstStep: Equatable {
    var text: String
    var action: PasskeyAction
    var isCreate: Bool
    var account: String
    var reason: String
  }
  /// The first step now (worked out when the card's step changes).
  private var firstStep: FirstStep?
  /// The first step's ask going now (set before it starts, so two updates in a row never start two). Its answer is
  /// acted on only while it's still this one: an ask the card ended (`endFirstStepAsk`) does nothing when it answers.
  private var firstStepAsk: UUID?
  /// This card, to the store's pre-approvals and hand-offs.
  let token = UUID()
  /// The Touch ID strip: the glyph, what the touch does, Use Password.
  private lazy var touchPart = TouchIDCardPart(app: app, id: "modal.passkey", title: "Sign in with Touch ID")
  /// The card goes if the store's question (or its answer) doesn't come in time: Chromium went elsewhere.
  private var touchDeadline: Task<Void, Never>?
  /// The cards in their Touch ID step, by their request: `ModalPresenter` leaves Chromium's close of that request to the
  /// card. Held weakly, and only while the card is in the step: a card that went (Esc, its page closed) holds nothing,
  /// so a later request can never be mistaken for it.
  private final class Held { weak var card: PasskeyModal?; init(_ card: PasskeyModal) { self.card = card } }
  private static var holding: [ObjectIdentifier: Held] = [:]
  static func holds(_ request: ObjectIdentifier) -> Bool {
    holding = holding.filter { $0.value.card?.touchStep != nil }
    return holding[request] != nil
  }
  /// Any card holds its request now (tests).
  static var holdsAny: Bool {
    holding = holding.filter { $0.value.card?.touchStep != nil }
    return !holding.isEmpty
  }

  init(app: AppState, request: any PasskeyRequest, onDismiss: @escaping () -> Void) {
    self.app = app
    self.request = request
    self.onDismiss = onDismiss
    state = request.state
    succeeded = request.didSucceed
    content = Content(app: app)
    super.init(frame: .zero)
    content.pick = { [weak self] index in self?.perform(rowAt: index) }
    host = ModalCardHost(app: app, identifier: "modal.passkey", content: content) { [weak self] in
      guard let self else { return ModalCardHost.Spec(buttons: []) }
      let card = self.card
      // A step with nothing under its text (Save, Touch ID canceled) keeps the card's 20 pt from the text to the
      // buttons (design rule K8), without the empty content's own gap on top.
      return ModalCardHost.Spec(title: card.title, icon: .symbol(card.icon), text: card.text, buttons: self.buttons(card),
                                 contentSpacing: card.content == .none && self.error == nil && !self.showsTouchID ? 0 : 12)
    }
    addSubview(host)
    syncContent(stepChanged: true)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var card: PasskeyCard {
    if let step = touchStep {
      if step.done { return PasskeyCard(icon: "checkmark.circle.fill", title: step.isCreate ? "Passkey saved" : "Signed in", buttons: []) }
      // Approved on the first step: nothing left to press while the store takes it.
      return PasskeyCard(icon: step.icon, title: step.title, text: step.text,
                         buttons: step.approved ? [] : [PasskeyCard.Button("Cancel", .cancel, .cancel)])
    }
    var base = PasskeyCard.card(for: state, succeeded: succeeded, dew: PasskeyService.recentStatus(for: state.rpID, browser: request.browser))
    // The store's own question has no other way: Chromium already sent the request to the store.
    if request is StorePasskeyQuestion { base.buttons.removeAll { $0.action == .startOver } }
    guard let first = firstStep else { return base }
    // The touch is the card's Save / Continue; its other ways and Cancel stay.
    return PasskeyCard(icon: base.icon, title: base.title, text: first.text, buttons: base.buttons.filter { $0.action != first.action })
  }
  private var showsTouchID: Bool { firstStep != nil || touchStep.map { !$0.done } ?? false }
  private var error: String? { localError ?? card.error }

  private var rows: [PasskeyCard.Row] {
    switch card.content {
    case .accounts(let rows), .mechanisms(let rows): return rows
    default: return []
    }
  }

  private func perform(_ action: PasskeyAction) {
    if touchStep != nil {
      // The Touch ID step's only button: the person's no, as the sheet's Cancel was.
      if action == .cancel { leaveTouchStep(cancelRequest: true) }
      return
    }
    // Another way or Cancel on the first step: its Touch ID wait ends unanswered.
    if firstStep != nil { endFirstStepAsk() }
    let step = touchStepAfter(action)
    if let step { enter(step) }
    let taken = request.perform(action)
    if step != nil, !taken { leaveTouchStep(cancelRequest: false, dismiss: false) }
    // Cancel ends the request: the card goes now (Chromium's close then finds it gone).
    if action == .cancel { onDismiss() }
  }

  // MARK: Touch ID in the card

  /// Touch ID can answer in Dew's view now, Dew's store answers the page, and the card knows its page.
  private var touchIDInCard: Bool {
    guard let passwords = app.passwords, passwords.passkeyStoreActive, request.browser != nil, !state.uiDisabled,
          !request.isClosed else { return false }
    return passwords.authenticator.canUseEmbeddedTouchID
  }

  private static func account(_ m: PasskeyState.Mechanism) -> String { m.name.isEmpty ? m.displayName ?? "" : m.name }

  /// The first step for the card's step: Dew's save card, or the sign-in card for one of Dew's passkeys, with a known
  /// account. Else nil: the card's own buttons.
  private func workOutFirstStep() -> FirstStep? {
    guard touchStep == nil, !succeeded, touchIDInCard else { return nil }
    let site = state.rpID.isEmpty ? "this site" : state.rpID
    switch state.step {
    case .chromeProfileCreatePasskey:
      let account = state.user.map { $0.name.isEmpty ? $0.displayName : $0.name } ?? ""
      guard !account.isEmpty else { return nil }
      return FirstStep(text: "\(PasskeyCard.literal(account)) · Saved in Dew."
                         + (state.offTheRecord ? " It stays in Dew after you close this workspace." : ""),
                       action: .createPasskeyAccept, isCreate: true, account: account, reason: "save a passkey for \(site)")
    case .selectPriorityMechanism where !state.isCreate:
      guard let i = state.priorityMechanism, state.mechanisms.indices.contains(i), state.mechanisms[i].isDewPasskey else { return nil }
      let account = Self.account(state.mechanisms[i])
      if let question = request as? StorePasskeyQuestion {
        // The store's words for macOS's sheet (the account as plain words); several passkeys: no account.
        return FirstStep(text: account.isEmpty ? "With one of your passkeys in Dew." : "As \(PasskeyCard.literal(account)).",
                         action: .priorityConfirm, isCreate: false, account: account, reason: question.reason)
      }
      guard !account.isEmpty else { return nil }
      return FirstStep(text: "As \(PasskeyCard.literal(account)).", action: .priorityConfirm, isCreate: false,
                       account: account, reason: "sign in to \(site) as \(account)")
    default:
      return nil
    }
  }

  /// The first step's glyph asks while the card shows it: a touch, or the store's own sheet from Use password (or
  /// Touch ID giving up), approves this request alone; the sheet's no is the person's no, as its Cancel.
  private func askFirstStep(_ first: FirstStep) {
    guard firstStepAsk == nil, !touchPart.isAsking, let passwords = app.passwords, let browser = request.browser else { return }
    let sheet = (passwords.passkeyService.verifier as? CardPasskeyVerifier)?.sheet ?? passwords.passkeyService.verifier
    let ask = UUID()
    firstStepAsk = ask
    Task { @MainActor [weak self] in
      guard let self else { return }
      let answer = await self.touchPart.ask(reason: first.reason, authenticator: passwords.authenticator) { reason in
        await sheet.verify(reason: reason)
      }
      // Ended by the card (another way, Cancel, the card went, Chromium moved on): nothing approved, nothing canceled.
      guard self.firstStepAsk == ask else { return }
      self.firstStepAsk = nil
      guard let answer, self.firstStep == first, self.touchStep == nil, !self.request.isClosed else { return }
      guard answer else {
        self.request.perform(.cancel)
        self.onDismiss()
        return
      }
      if let question = self.request as? StorePasskeyQuestion {
        // The store's own question: the touch is its answer, and the store's answer to this page is this card's.
        question.verifiedInCard = true
        passwords.passkeyCards.answering(self, rpID: self.state.rpID, browser: browser)
      } else {
        passwords.passkeyCards.approve(self, rpID: self.state.rpID, browser: browser, isCreate: first.isCreate, account: first.account)
      }
      let shown = self.card
      self.enter(TouchStep(icon: shown.icon, title: shown.title, text: first.text, isCreate: first.isCreate, from: self.state.step,
                           approved: true))
      if !self.request.perform(first.action) { self.leaveTouchStep(cancelRequest: false, dismiss: false) }
    }
  }

  /// Ends the first step's ask: its wait, and the store's sheet if Use password (or Touch ID giving up) has it up.
  private func endFirstStepAsk() {
    guard firstStepAsk != nil else { return }
    firstStepAsk = nil
    touchPart.cancel()
  }

  /// The Touch ID step a yes leads to: a pick of one of Dew's passkeys among several (the first step covers Save and
  /// Continue). Else nil: the sheet, as before.
  private func touchStepAfter(_ action: PasskeyAction) -> TouchStep? {
    guard touchIDInCard else { return nil }
    let site = state.rpID.isEmpty ? "this site" : state.rpID
    switch action {
    case .mechanism(let i) where state.step == .mechanismSelection && !state.isCreate:
      guard state.mechanisms.indices.contains(i), state.mechanisms[i].isDewPasskey else { return nil }
      let account = Self.account(state.mechanisms[i])
      return TouchStep(icon: "person.badge.key.fill", title: "Sign in to \(site)",
                       text: account.isEmpty ? "One of your passkeys in Dew." : "As \(PasskeyCard.literal(account)).",
                       isCreate: false, from: state.step)
    default:
      return nil
    }
  }

  private func enter(_ step: TouchStep) {
    guard let browser = request.browser else { return }
    touchStep = step
    firstStep = nil
    Self.holding[ObjectIdentifier(request)] = Held(self)
    // A pick waits for the store's question in the card; an approved first step has its answer already.
    if !step.approved { app.passwords?.passkeyCards.add(self, rpID: state.rpID, browser: browser, isCreate: step.isCreate) }
    syncContent(stepChanged: true)
    leave(after: .seconds(step.approved ? PasskeyPreApprovals.lifetime : PasskeyCardHandOffs.window))
  }

  /// The store took this card's first-step approval for its request: "Passkey saved" / "Signed in" once it answers.
  func approvalTaken() {
    guard touchStep?.approved == true else { return }
    leave(after: .seconds(5))
  }

  /// The store asks for this card's request: the glyph waits for a touch (`TouchIDCardPart.ask`). Use password, or
  /// Touch ID giving up or gone, asks with `sheet`, the store's own sheet verifier (`CardPasskeyVerifier.sheet`): it
  /// goes with a canceled request, and never says yes on a Mac that can't verify the person.
  func askInCard(_ verification: PasskeyVerification, sheet: any PasskeyVerifying) async -> Bool {
    guard touchStep != nil, let authenticator = app.passwords?.authenticator else { return false }
    touchDeadline?.cancel()
    let ok = await touchPart.ask(reason: verification.reason, authenticator: authenticator) { reason in
      await sheet.verify(reason: reason)
    } ?? false
    guard touchStep != nil else { return false }
    // A yes: "Passkey saved" / "Signed in" once the store answers the page (`storeAnswered`). A no: the card goes, and
    // Chromium says what happened in a card of its own, as after the sheet.
    if ok { leave(after: .seconds(5)) } else { leaveTouchStep(cancelRequest: false) }
    return ok
  }

  /// The store's question went away unanswered (the page gave up, or Chromium canceled it).
  func cancelAsk() {
    guard touchStep != nil else { return }
    leaveTouchStep(cancelRequest: false)
  }

  /// The store answered this card's page: a moment of "Passkey saved" / "Signed in" when it worked; else the card goes.
  func storeAnswered(ok: Bool) {
    guard touchStep != nil else { return }
    guard ok else { return leaveTouchStep(cancelRequest: false) }
    touchStep?.done = true
    syncContent(stepChanged: true)
    leave(after: PasskeyModalView.doneDuration)
  }

  private func leave(after delay: Duration) {
    touchDeadline?.cancel()
    touchDeadline = Task { @MainActor [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled, self.touchStep != nil else { return }
      // Still waiting for a touch: the store's question came; the person decides.
      if self.touchStep?.approved != true, self.touchPart.isAsking { return }
      self.leaveTouchStep(cancelRequest: false)
    }
  }

  /// Ends the Touch ID step: any wait answers no, the hand-off goes, and the card with it (unless Chromium took the
  /// request elsewhere and the card follows its steps again: `dismiss` false).
  private func leaveTouchStep(cancelRequest: Bool, dismiss: Bool = true) {
    guard touchStep != nil else { return }
    touchDeadline?.cancel()
    touchDeadline = nil
    touchStep = nil
    touchPart.cancel()
    app.passwords?.passkeyCards.remove(self)
    Self.holding[ObjectIdentifier(request)] = nil
    if cancelRequest, !request.isClosed { request.perform(.cancel) }
    if dismiss { onDismiss() } else { syncContent(stepChanged: true) }
  }

  private func perform(rowAt index: Int) {
    guard !state.uiDisabled, rows.indices.contains(index) else { return }
    perform(rows[index].action)
  }

  /// The PIN fields' button: checked here first (a new PIN's length and confirmation), then given to the key.
  private func submitPIN() {
    guard !state.uiDisabled else { return }
    let pin = content.pin.value, confirmation = content.confirmation.value
    if card.content == .newPIN, let problem = PasskeyCard.newPINProblem(pin, confirmation: confirmation, minLength: state.pinMinLength) {
      localError = problem
      syncContent(stepChanged: false)
      return
    }
    guard !pin.isEmpty else { return }
    content.pin.value = ""
    content.confirmation.value = ""
    localError = nil
    request.enterPIN(pin)
    syncContent(stepChanged: false)
  }

  private func buttons(_ card: PasskeyCard) -> [PromptCard.Button] {
    card.buttons.map { button in
      // One filled button at most (design rule K3): a way besides the main one (Other Ways, Use a phone instead) is the
      // quiet cancel style beside Cancel, without Esc, which stays Cancel's (design rule C2: secondary buttons stay
      // neutral).
      let role: ActionButtonRole = button.role == .main ? .mainAction : .cancelAction
      return PromptCard.Button(title: button.title, role: role, keys: button.closes ? ["esc"] : [],
                               testID: "modal.passkey.button.\(button.title)", shortcutEnabled: button.role != .secondary) { [weak self] in
        if let action = button.action { self?.perform(action) } else { self?.submitPIN() }
      }
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard window != nil else {
      // Taken down while asking (Esc, the page closed): the store hears no. A card moving to another window comes back
      // at once.
      if touchStep != nil || touchPart.isAsking {
        // Kept until the check runs, so the step (its hold, its hand-off, its approval, any wait) always ends.
        DispatchQueue.main.async { [self] in
          guard window == nil else { return }
          endFirstStepAsk()
          leaveTouchStep(cancelRequest: false, dismiss: false)
        }
      }
      return
    }
    request.onChange = { [weak self] in self?.refresh() }
    refresh()
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      // Not while out of sight: Return would take the picked way unseen.
      guard let self, event.window === self.window, !self.isHiddenOrHasHiddenAncestor, PageCardsLayerView.takesKeys(self) else {
        return event
      }
      return self.moveSelection(event) ? nil : event
    }
    focusPIN()
  }

  private func refresh() {
    let previous = state.step
    state = request.state
    succeeded = request.didSucceed
    // Waiting for the store's question, Chromium put a card step up again instead of closing (a dispatch that didn't
    // happen): the card follows it.
    if let step = touchStep, !step.done, !touchPart.isAsking, !request.isClosed,
       ![.other, .notStarted, .closed, step.from].contains(state.step) {
      leaveTouchStep(cancelRequest: false, dismiss: false)
    }
    let stepChanged = state.step != previous
    if stepChanged {
      content.pin.value = ""
      content.confirmation.value = ""
      localError = nil
      selected = 0
    } else if state.pinError != .none {
      // The engine said why the PIN didn't work: its message, not the card's own.
      localError = nil
    }
    syncContent(stepChanged: stepChanged)
  }

  private func syncContent(stepChanged: Bool) {
    if stepChanged || firstStep != nil {
      let first = workOutFirstStep()
      // The first step went (another step, Chromium moved on): its wait ends unanswered.
      if first != firstStep, firstStep != nil { endFirstStepAsk() }
      firstStep = first
    }
    content.show(card.content, error: error, selected: selected, disabled: state.uiDisabled)
    // The strip says what the touch does: saves this passkey, or signs in with it.
    touchPart.title = (touchStep?.isCreate ?? firstStep?.isCreate ?? state.isCreate) ? "Save with Touch ID" : "Sign in with Touch ID"
    content.showTouchID(showsTouchID ? touchPart : nil)
    let done = succeeded || touchStep?.done == true
    let step = touchStep != nil ? "touchID" : state.step.rawValue
    ViewAnchors.tag(self, done ? "modal.passkey.done" : "modal.passkey.step.\(step)")
    host?.rebuild()
    host?.card?.setAccessibilityValue(done ? "done" : step)
    sizeChanged()
    if stepChanged { focusPIN() }
    if let first = firstStep, window != nil { askFirstStep(first) }
  }

  /// A PIN step's first field takes the keys when it comes (`.onAppear { pinFocused = true }`).
  private func focusPIN() {
    guard card.content == .pinEntry || card.content == .newPIN else { return }
    // Only on the card that takes the keys: keys typed in the other pane's page must never become PIN attempts.
    DispatchQueue.main.async { [weak self] in
      guard let self, PageCardsLayerView.takesKeys(self) else { return }
      self.content.pin.focus()
    }
  }

  /// ↑ / ↓ pick an account or a way, Return takes it (plain keys only, not while a text field has the keyboard).
  private func moveSelection(_ event: NSEvent) -> Bool {
    let rows = rows
    guard !rows.isEmpty, !state.uiDisabled, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
          !(event.window?.firstResponder is NSText) else { return false }
    switch event.keyCode {
    case 125: selected = min(selected + 1, rows.count - 1)
    case 126: selected = max(selected - 1, 0)
    case 36, 76:
      perform(rows[min(selected, rows.count - 1)].action)
      return true
    default: return false
    }
    content.show(card.content, error: error, selected: selected, disabled: state.uiDisabled)
    return true
  }

  override var fittingSize: NSSize { host.fittingSize }

  override func layout() {
    super.layout()
    host.frame = bounds
  }

  /// The card's content (`VStack(spacing: 8) { content; error }`): nothing for a step with none and no error (the empty
  /// stack still takes its place, 0 pt).
  final class Content: NSView, WidthMeasured {
    private let app: AppState
    var pick: ((Int) -> Void)?
    let pin: ModalField
    let confirmation: ModalField
    private let qr = QRCode()
    private let keyLine = wrappingLabel("Or insert your security key", size: 12, color: .secondaryLabelColor, lines: 1)
    private let keySymbol = StillLayer()
    private let spinner = NSProgressIndicator()
    private let errorLabel = wrappingLabel("", size: 12, color: .mildDanger, alignment: .center)
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private var rowViews: [Row] = []
    private var shown: PasskeyCard.Content = .none
    private var errorText: String?
    /// The Touch ID step's glyph and Use password, in place of a step's content.
    private var touch: TouchIDCardPart?

    init(app: AppState) {
      self.app = app
      pin = ModalField(app: app, placeholder: "PIN", secure: true)
      confirmation = ModalField(app: app, placeholder: "Confirm PIN", secure: true)
      super.init(frame: .zero)
      AccessibilityFixes.setIdentifier("modal.passkey.pin", on: pin.field)
      AccessibilityFixes.setIdentifier("modal.passkey.pinConfirm", on: confirmation.field)
      // Tab goes between the new PIN and its confirmation.
      pin.field.nextKeyView = confirmation.field
      confirmation.field.nextKeyView = pin.field
      for view in [qr, keyLine, spinner, pin, confirmation, errorLabel, scroll] as [NSView] { addSubview(view) }
      wantsLayer = true
      layer?.addSublayer(keySymbol)
      spinner.style = .spinning
      spinner.controlSize = .small
      spinner.isIndeterminate = true
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.documentView = list
      errorLabel.setAccessibilityIdentifier("modal.passkey.error")
      keyLine.setAccessibilityLabel("Or insert your security key")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func show(_ content: PasskeyCard.Content, error: String?, selected: Int, disabled: Bool) {
      shown = content
      errorText = error
      errorLabel.stringValue = error ?? ""
      var rows: [PasskeyCard.Row] = []
      var hasQR = false, hasKeyLine = false
      switch content {
      case .qr(let text, let securityKey):
        qr.text = text
        hasQR = true
        hasKeyLine = securityKey
      case .accounts(let r), .mechanisms(let r): rows = r
      default: break
      }
      qr.isHidden = !hasQR
      keyLine.isHidden = !hasKeyLine
      keySymbol.isHidden = !hasKeyLine
      let spins = content == .spinner
      spinner.isHidden = !spins
      if spins { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
      pin.isHidden = !(content == .pinEntry || content == .newPIN)
      pin.field.placeholderString = content == .newPIN ? "New PIN" : "PIN"
      confirmation.isHidden = content != .newPIN
      scroll.isHidden = rows.isEmpty
      while rowViews.count < rows.count {
        let index = rowViews.count
        let row = Row(app: app)
        row.tap = { [weak self] in self?.pick?(index) }
        list.addSubview(row)
        rowViews.append(row)
      }
      while rowViews.count > rows.count { rowViews.removeLast().removeFromSuperview() }
      for (index, row) in rows.enumerated() {
        if case .mechanism = row.action {
          rowViews[index].show(row, id: "modal.passkey.mechanism.\(index)", selected: index == selected, disabled: disabled)
        } else {
          rowViews[index].show(row, id: "modal.passkey.account.\(index)", selected: index == selected, disabled: disabled)
        }
      }
      errorLabel.isHidden = error == nil
      needsLayout = true
    }

    func showTouchID(_ part: TouchIDCardPart?) {
      guard part !== touch else { return }
      touch?.removeFromSuperview()
      if let part { addSubview(part) }
      touch = part
      needsLayout = true
    }

    private var width: CGFloat { PromptCard.width - 40 }
    private var rowsHeight: CGFloat { rowViews.isEmpty ? 0 : rowViews.reduce(0) { $0 + $1.height } + CGFloat(rowViews.count - 1) * 4 }
    /// Up to 200 pt, then it scrolls (`.frame(maxHeight: 200)`; four rows or fewer at their own height).
    private var listHeight: CGFloat { min(rowsHeight, 200) }
    private var keyLineHeight: CGFloat { ceil(keyLine.intrinsicContentSize.height) }

    /// The QR code's side, its white margin in, at a width: in a narrow pane's card (`PasskeyQRCode`'s
    /// `modalCardRoom`) it shrinks to the card's inside, still square.
    private func qrSide(_ width: CGFloat) -> CGFloat { max(0, min(QRCode.side, width)) }

    /// The content's own part's height (`content(_:)`) at a width.
    private func partHeight(width: CGFloat) -> CGFloat {
      if let touch { return touch.height(width: width) }
      switch shown {
      case .none: return 0
      case .qr(_, let securityKey): return qrSide(width) + (securityKey ? 12 + keyLineHeight : 0)
      case .spinner: return 16
      case .pinEntry: return pin.height
      case .newPIN: return pin.height + 5 + confirmation.height
      case .accounts, .mechanisms: return listHeight
      }
    }

    private func errorHeight(width: CGFloat) -> CGFloat {
      guard errorText != nil else { return 0 }
      errorLabel.preferredMaxLayoutWidth = width
      return ceil(errorLabel.intrinsicContentSize.height)
    }

    override var fittingSize: NSSize { NSSize(width: width, height: height(width: width)) }

    func height(width: CGFloat) -> CGFloat {
      let parts = [shown == .none && touch == nil ? nil : partHeight(width: width),
                   errorText == nil ? nil : errorHeight(width: width)].compactMap { $0 }
      return parts.reduce(0, +) + CGFloat(max(0, parts.count - 1)) * 8
    }

    override func layout() {
      super.layout()
      let w = bounds.width
      var y: CGFloat = 0
      if let touch {
        let h = touch.height(width: w)
        touch.frame = CGRect(x: 0, y: 0, width: w, height: h)
        y = h
      }
      // The Touch ID step's part stands in for the step's content.
      switch touch == nil ? shown : .none {
  
      case .none: break
      case .qr(_, let securityKey):
        let side = qrSide(w)
        qr.frame = CGRect(x: ((w - side) / 2).rounded(), y: 0, width: side, height: side)
        y = side
        if securityKey {
          // `Label(_, systemImage: "key.horizontal")`: the symbol, 6 pt, the words; centered, callout in secondary.
          let appearance = effectiveAppearance, scale = window?.backingScaleFactor ?? 2
          let image = SymbolImages.image("key.horizontal", pointSize: 12, color: .secondaryLabelColor, appearance: appearance, scale: scale)
          let iw = image?.size.width ?? 0
          let s = keyLine.intrinsicContentSize
          let total = iw + (iw > 0 ? 6 : 0) + s.width
          let x = ((w - total) / 2).rounded()
          let ly = y + 12
          if let image {
            image.apply(to: keySymbol)
            keySymbol.frame = CGRect(x: x, y: ly + (keyLineHeight - image.size.height) / 2, width: image.size.width, height: image.size.height)
          }
          keyLine.frame = CGRect(x: x + iw + (iw > 0 ? 6 : 0) - 2, y: ly, width: min(s.width + 4, w), height: keyLineHeight)
          y = ly + keyLineHeight
        }
      case .spinner:
        spinner.frame = CGRect(x: ((w - 16) / 2).rounded(), y: 0, width: 16, height: 16)
        y = 16
      case .pinEntry:
        pin.frame = CGRect(x: 0, y: 0, width: w, height: pin.height)
        y = pin.height
      case .newPIN:
        pin.frame = CGRect(x: 0, y: 0, width: w, height: pin.height)
        confirmation.frame = CGRect(x: 0, y: pin.height + 5, width: w, height: confirmation.height)
        y = pin.height + 5 + confirmation.height
      case .accounts, .mechanisms:
        scroll.frame = CGRect(x: 0, y: 0, width: w, height: listHeight)
        var ry: CGFloat = 0
        for row in rowViews {
          row.frame = CGRect(x: 0, y: ry, width: w, height: row.height)
          ry += row.height + 4
        }
        list.frame = CGRect(x: 0, y: 0, width: w, height: max(0, ry - 4))
        y = listHeight
      }
      if errorText != nil {
        if shown != .none || touch != nil { y += 8 }
        errorLabel.frame = CGRect(x: 0, y: y, width: w, height: errorHeight(width: w))
      }
    }

    final class FlippedView: NSView {
      override var isFlipped: Bool { true }
    }

    /// The caBLE QR code a phone's camera scans (`FIDO:/…`), drawn sharp on white: 168 pt, 10 pt in, r12 with a 7 %
    /// black rim.
    final class QRCode: NSView {
      static let side: CGFloat = 168 + 20
      private let code = StillLayer()
      var text = "" { didSet { if text != oldValue { drawCode() } } }

      override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor
        // `.interpolation(.none)`: each module stays a sharp square.
        code.magnificationFilter = .nearest
        layer?.addSublayer(code)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("QR code for your phone")
        setAccessibilityIdentifier("modal.passkey.qr")
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      private func drawCode() {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { code.contents = nil; return }
        code.contents = CIContext().createCGImage(output, from: output.extent)
      }

      override func layout() {
        super.layout()
        code.frame = bounds.insetBy(dx: 10, dy: 10)
      }
    }

    /// An account or a way: its symbol (16 pt in the accent, 22 wide), 10 pt, its title (medium, middle-truncated) over
    /// its subtitle (caption, secondary), and while picked the Return key (15 pt, the neutral text key); 6 × 8 pt in, r8, the
    /// accent at 14 % while picked, else primary at 4 %.
    final class Row: NSView {
      /// The first click into a window that isn't key (or with Dew behind) presses it.
      override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
      private let app: AppState
      private let icon = StillLayer()
      private let title = wrappingLabel("", size: 13, weight: .medium, lines: 1)
      private let subtitle = wrappingLabel("", size: 10, color: .secondaryLabelColor, lines: 1)
      private var keyLayers: [CALayer] = []
      private var symbol = ""
      private var picked = false
      private var disabled = false
      /// The press: down and springing back (design rule M2), as a list row's.
      private let press = PressBounce.tab
      private var colors = PaletteColors()
      private var paletteObservation: StateObservation?
      var tap: (() -> Void)?

      init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.addSublayer(icon)
        title.lineBreakMode = .byTruncatingMiddle
        subtitle.lineBreakMode = .byTruncatingMiddle
        addSubview(title)
        addSubview(subtitle)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        Pointer.button(self) { [weak self] in !(self?.disabled ?? true) }
        paletteObservation = PaletteColors.observe({ [weak app] in app?.palette }) { [weak self] colors in
          self?.colors = colors
          self?.needsLayout = true
        }
      }

      @available(*, unavailable)
      required init?(coder: NSCoder) { fatalError() }

      override var isFlipped: Bool { true }

      /// 6 pt above and below its title and subtitle (1 pt apart), or its 16 pt symbol when taller.
      var height: CGFloat {
        let t = ceil(title.intrinsicContentSize.height)
        let words = subtitle.isHidden ? t : t + 1 + ceil(subtitle.intrinsicContentSize.height)
        return 12 + max(words, 16)
      }

      func show(_ row: PasskeyCard.Row, id: String, selected: Bool, disabled: Bool) {
        symbol = row.icon
        title.stringValue = row.title
        subtitle.stringValue = row.subtitle ?? ""
        subtitle.isHidden = row.subtitle == nil
        picked = selected
        self.disabled = disabled
        setAccessibilityLabel(row.title)
        setAccessibilitySelected(selected)
        setAccessibilityEnabled(!disabled)
        setAccessibilityIdentifier(id)
        ViewAnchors.tag(self, id)
        needsLayout = true
      }

      override func layout() {
        super.layout()
        let appearance = effectiveAppearance, scale = window?.backingScaleFactor ?? 2
        layer?.backgroundColor = (picked ? colors.accent.opacity(0.14) : NSColor.labelColor.opacity(0.04)).cgColor(in: appearance)
        alphaValue = disabled ? 0.5 : 1
        if let image = SymbolImages.image(symbol, pointSize: 16, color: colors.accent, appearance: appearance, scale: scale) {
          image.apply(to: icon)
          icon.frame = CGRect(x: 8 + (22 - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                              width: image.size.width, height: image.size.height)
        }
        for layer in keyLayers { layer.removeFromSuperlayer() }
        keyLayers = []
        var right = bounds.width - 8
        // The neutral key hint, never the accent (design rule K16), as the field's suggestions draw theirs.
        if picked, let cap = Keycap.image("return", highlighted: true, size: 15, style: .text, colors: colors, appearance: appearance,
                                          scale: scale),
           let parent = layer {
          right -= cap.layout.width
          Keycap.place([cap], in: &keyLayers, parent: parent, x: right, midY: bounds.height / 2, scale: scale)
          right -= 4
        }
        let x: CGFloat = 8 + 22 + 10
        let room = max(0, right - x)
        let t = title.intrinsicContentSize
        let s = subtitle.isHidden ? .zero : subtitle.intrinsicContentSize
        let h = t.height + (subtitle.isHidden ? 0 : 1 + s.height)
        let top = ((bounds.height - h) / 2).rounded()
        title.frame = CGRect(x: x - 2, y: top, width: min(t.width, room + 4), height: t.height)
        subtitle.frame = CGRect(x: x - 2, y: top + t.height + 1, width: min(s.width, room + 4), height: s.height)
      }

      // Pointer action: none — a button
      override func mouseDown(with event: NSEvent) { if !disabled { press.down(self) } }
      // Pointer action: none — a button
      override func mouseDragged(with event: NSEvent) { if !disabled { press.dragged(event, in: self) } }
      // Pointer action: none — a button
      override func mouseUp(with event: NSEvent) {
        press.up(self)
        if !disabled, bounds.contains(convert(event.locationInWindow, from: nil)) { tap?() }
      }
      override func accessibilityPerformPress() -> Bool {
        guard !disabled else { return false }
        tap?()
        return true
      }
    }
  }
}
