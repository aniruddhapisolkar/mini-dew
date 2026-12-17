import AppKit
import DewCore

/// The sign-in modal (Account/SignInModalView.swift's `SignInModalView()`, `welcomeWindow == false`: `modalBody`, in
/// AppKit): the signed-out window's card column on its own, close to what you get on first launch when signed out,
/// 380 × 480 (`ModalLayout.signInSize`), on the panel glass (r18, its rim and clip 1 pt in) with the panel outline
/// (primary 5 %) and the sign-in's neutral frost over the glass (`SetupNeutralFrost`, design rule C8). The card's
/// pieces (`SignInCard`'s): the logo 32 pt down and 35 in, the footer 32 above the bottom, and between them, centered,
/// the step's column, 310 pt wide:
///
/// - Sign in to Dew (display 30 bold), the line under it (14, gray), Continue with Google / Apple, "or", the email and its
///   arrow; what's under way or went wrong 14 pt under the email, over the space below.
/// - Check your email, Sign in to Dew? (a link from a page or another app), What should we call you? and You're signed
///   in: the card's steps, the title, the text, then the step's field, buttons and status.
///
/// Esc presses "Use a different email" (code), Cancel (link) and Skip (name), Return presses Done (signed in), as their
/// `keyboardShortcut`s do; Return in a field submits it. The code signs in by itself at its sixth digit; "Sign in as"
/// takes a click only after a second. A sign-in link dropped on the modal signs in.
@MainActor
final class SignInModal: SizedModal, NSTextFieldDelegate {
  static let width = ModalLayout.signInSize.width
  static let height = ModalLayout.signInSize.height
  /// `SignInModalMetrics`: 35 pt either side of the 310 pt column, 32 above and below.
  private static let inset: CGFloat = 35
  private static let verticalInset: CGFloat = 32
  private static let columnWidth = SignInCard.columnWidth
  /// `PanelGlass(cornerRadius: 18, rimInset: 1)` with its r18 `panelOverlay`, as the dialogs' (`ModalDialogView`).
  override var isR18Panel: Bool { true }

  private let app: AppState
  private let env: CommandEnvironment
  private let glass: PanelGlass
  private let frost = SetupNeutralFrost()
  private let outline = StillShapeLayer()
  private let logo = SignInLogo()
  private let footer = SignInFooter()
  private var column: SignInColumn?
  /// What the column was built from (`stateKey()`), and its step ("welcome", "code", "link", "name", "in", "none").
  private var shownKey: String?
  private var shownKind = ""
  private let providers = SignInProviders()
  private var observation: StateObservation?
  private var monitor: Any?
  private var wasInWindow = false
  // The fields keep what's typed across the steps (`@State email / code / name`).
  private let email = SignInField(placeholder: "Email", contentType: .emailAddress)
  private let code = SignInField(placeholder: "6-digit code", size: 15, weight: .medium, design: .monospaced,
                                 contentType: .oneTimeCode)
  private let name = SignInField(placeholder: "Your name")
  /// "Sign in as" takes a click only after a moment (`confirmEnabled`).
  private var confirmEnabled = false
  private var confirmGeneration = 0
  private weak var confirmButton: SignInButton?
  /// The step's `.keyboardShortcut(.cancelAction)` / `.keyboardShortcut(.defaultAction)` button, while it can be pressed.
  private var cancelShortcut: (() -> Void)?
  private var defaultShortcut: (() -> Void)?

  private var backend: DewBackend? { env.backend }
  private var account: DewAccount? { backend?.account }
  /// Shown as a sheet over Settings: what ends it (Done, Cancel, signed in), Settings staying open. Nil: the card is the
  /// modal, and those end it with `modals.dismiss()` as before.
  private let close: (@MainActor () -> Void)?

  init(app: AppState, env: CommandEnvironment, close: (@MainActor () -> Void)? = nil) {
    self.app = app
    self.env = env
    self.close = close
    glass = PanelGlass(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    // `panelOverlay`'s `smoothCornerRadius(18, insetBy: 1)` clips the glass 1 pt in (r17); its rim is on that edge.
    glass.cornerRadius = 17
    glass.rimInset = 0
    addSubview(glass)
    frost.cornerRadius = 17
    if SetupGlassLook.neutral { addSubview(frost) }
    outline.fillColor = nil
    outline.lineWidth = 1
    outline.zPosition = 5
    layer?.addSublayer(outline)
    addSubview(logo)
    footer.open = { [weak self] in self?.openPrivacyPolicy() }
    addSubview(footer)
    ViewAnchors.tag(self, "signin.modal")

    for field in [email, code, name] { field.field.delegate = self }
    AccessibilityFixes.setIdentifier("signin.email", on: email.field)
    AccessibilityFixes.setIdentifier("signin.code", on: code.field)
    AccessibilityFixes.setIdentifier("signin.name", on: name.field)
    // The wells' E2E frames (`SignInFieldRow`'s `fieldID`, on the well round the field), and the code field's own.
    ViewAnchors.tag(email, "signin.email")
    ViewAnchors.tag(code, "signin.code")
    ViewAnchors.tag(name, "signin.name")

    // Pointer action: sign-in-drop
    registerForDraggedTypes([.URL, .string])
    // `onAppear`.
    if case .failed = account?.signInStep { account?.resetSignIn() }
    observation = StateObservation(read: { [weak self] in _ = self?.stateKey() }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
    // A Text size change makes the step's column again at the new size (its rows' fonts are made with it).
    DewType.observe(self) { [weak self] in
      self?.shownKey = nil
      self?.rebuild()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  // MARK: In a window

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    guard window != nil else {
      if wasInWindow { disappeared() }
      wasInWindow = false
      return
    }
    wasInWindow = true
    focusForStep()
    // Esc / Return press the step's cancel / default button (`keyboardShortcut`), while the modal is in a window.
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, event.window === self.window, event.significantModifiers.isEmpty else { return event }
      if event.isEscapeKey, let cancel = self.cancelShortcut {
        cancel()
        return nil
      }
      if event.isReturnKey, let press = self.defaultShortcut {
        press()
        return nil
      }
      return event
    }
  }

  /// `onDisappear`: the provider's window or session goes, and a failure or a link's question with it.
  private func disappeared() {
    providers.cancel()
    if account?.isSignedIn == true { env.backend?.signInAsk = nil }
    if case .failed = account?.signInStep { account?.resetSignIn() }
    if case .confirmLink = account?.signInStep { account?.resetSignIn() }
  }

  // MARK: The step

  private var working: Bool { account?.signInStep == .working || providers.isWorking }
  /// What asked for the account (`DewBackend.askToSignIn(for:)`), read live: every way to the card sets it (nil for a
  /// plain sign-in), so a card going never touches the next one's. Signing in answers it.
  private var ask: SignInAsk? { env.backend?.signInAsk }
  private var codeComplete: Bool { code.value.filter(\.isNumber).count == 6 }

  /// What the column shows (everything `modalColumn(_:)` reads); the column is built again when it changes.
  private func stateKey() -> String {
    guard let account else { return "none" }
    switch account.signInStep {
    case .waitingForCode(let address):
      return "code|\(address)|\(account.isSubmittingCode)|\(account.codeError ?? "")|\(account.codeResent)"
    case .confirmLink(let address, _):
      return "link|\(address)|\(account.isSignedIn)|\(account.profile?.email ?? "")|\(downloadsStop(for: address) ?? "")"
    case .askForName:
      return "name|\(account.isSavingName)|\(account.nameError ?? "")"
    default:
      if account.isSignedIn, let profile = account.profile { return "in|\(profile.email)" }
      return "welcome|\(String(describing: account.signInStep))|\(providers.isWorking)|\(providers.isWaitingForSafari)|"
        + "\(providers.isSigningInWithApple)|\(account.signedOutReason ?? "")|\(ask?.line ?? "")"
    }
  }

  private func rebuild() {
    let key = stateKey()
    guard key != shownKey else { return }
    shownKey = key
    // The field being typed in keeps the keyboard and its caret (it moves to the new column).
    var editing: (field: NSTextField, selection: NSRange)?
    if let editor = window?.firstResponder as? NSText, let owner = editor.delegate as? NSTextField {
      editing = (owner, editor.selectedRange)
    }
    cancelShortcut = nil
    defaultShortcut = nil
    confirmButton = nil
    let next = makeColumn()
    column?.removeFromSuperview()
    addSubview(next)
    column = next
    let kind = String(key.prefix { $0 != "|" })
    if kind != shownKind {
      shownKind = kind
      appeared(kind)
    }
    sizeChanged()
    if let editing, editing.field.window != nil, editing.field.currentEditor() == nil {
      window?.makeFirstResponder(editing.field)
      if let editor = editing.field.currentEditor() {
        let length = (editor.string as NSString).length
        let location = min(editing.selection.location, length)
        editor.selectedRange = NSRange(location: location, length: min(editing.selection.length, length - location))
      }
    }
  }

  /// A step comes in: its field takes the keyboard (`onAppear { focusedField = … }`); "Sign in as" waits a second
  /// (its `.task`).
  private func appeared(_ kind: String) {
    if kind == "link" {
      confirmEnabled = false
      confirmGeneration += 1
      let generation = confirmGeneration
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
        guard let self, self.confirmGeneration == generation else { return }
        self.confirmEnabled = true
        self.confirmButton?.isEnabledButton = true
      }
    }
    focusForStep()
  }

  private func focusForStep() {
    switch shownKind {
    case "welcome": focusSoon(email)
    case "code": focusSoon(code)
    // The column is made again under the step as it appears: once more after a moment (the card's `.task`).
    case "name":
      focusSoon(name)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        guard let self, self.shownKind == "name" else { return }
        self.focus(self.name)
      }
    default: break
    }
  }

  private func focusSoon(_ field: SignInField) {
    DispatchQueue.main.async { [weak self, weak field] in
      guard let self, let field, self.window != nil, field.window === self.window else { return }
      self.focus(field)
    }
  }

  private func focus(_ field: SignInField) {
    guard let window = field.window else { return }
    if field.field.currentEditor() == nil || window.firstResponder !== field.field.currentEditor() { window.makeFirstResponder(field.field) }
  }

  // MARK: The column

  private func makeColumn() -> SignInColumn {
    guard let account else {
      return SignInColumn(rows: [.init(TextRow("Dew isn't available in this build.", size: 14,
                                                       color: .secondaryLabelColor), 0)])
    }
    switch account.signInStep {
    case .waitingForCode(let address): return waiting(account, email: address)
    case .confirmLink(let address, _): return confirmLink(account, email: address)
    case .askForName: return askForName(account)
    default:
      if account.isSignedIn, let profile = account.profile { return signedIn(profile) }
      return welcome(account)
    }
  }

  /// A step's title (display 30 bold) and its line (14, gray; "**email**" in it bold), 10 apart (`SignInStepTitle`,
  /// `SignInStepText`).
  private func step(_ title: String, _ text: String) -> [SignInColumn.Row] {
    let body = NSMutableAttributedString()
    for (k, part) in text.components(separatedBy: "**").enumerated() {
      body.append(NSAttributedString(string: part, attributes: [.font: DewType.font(14, weight: k % 2 == 1 ? .bold : .regular),
                                                                .foregroundColor: NSColor.secondaryLabelColor]))
    }
    // text-size: a hero title (display at 30, as the setup's), fixed at every size.
    return [.init(TextRow(attributed: NSAttributedString(string: title, attributes: [.font: DewFont.display(30, weight: .bold),
                                                                                       .foregroundColor: NSColor.labelColor])), 0),
            .init(TextRow(attributed: body), 10)]
  }

  private func errorRow(_ message: String) -> NSView {
    SignInModalLabel(message, font: DewType.font(12.5), color: .alert).with { ViewAnchors.tag($0, "signin.error") }
  }

  private func welcome(_ account: DewAccount) -> SignInColumn {
    let working = self.working
    let google = SignInButton(kind: .google, title: "Continue with Google", image: Bundle.main.image(forResource: "google")
                                    ?? DewImage.nsImage(named: "google")) { [weak self] in self?.signInWithGoogle() }
    google.isEnabledButton = !working
    google.tagE2E("signin.google")
    let apple = SignInButton(kind: .apple, title: "Continue with Apple", symbol: "applelogo") { [weak self] in self?.signInWithApple() }
    apple.isEnabledButton = !working
    apple.tagE2E("signin.apple")
    email.isEnabled = !working
    let field = SignInFieldRow(field: email, buttonID: "signin.continueEmail", disabled: working) { [weak self] in self?.continueWithEmail() }
    // Asked by AI or Sync: what needs the account, in one line.
    var rows = step("Sign in to Dew", ask?.line ?? "Sync your workspaces and pages across your Macs, and use Dew Agent.")
    if let ask, let line = rows.last?.view { ViewAnchors.tag(line, "signin.askLine.\(ask == .ai ? "ai" : "sync")") }
    rows += [.init(google, 20), .init(apple, 9), .init(SignInOrDivider(), 9 + 2), .init(field, 9 + 2)]
    // What's under way, what went wrong, or why the account was signed out: 14 pt under the email (over the space below).
    let status: NSView?
    if providers.isWorking {
      let cancel = SignInLink(title: "Cancel") { [weak self] in self?.providers.cancel() }
      cancel.tagE2E("signin.cancelProvider")
      status = SignInLoadingRow(providers.isWaitingForSafari ? "Finish signing in with Apple in Safari" : providers.isSigningInWithApple
                                      ? "Finish signing in with Apple" : "Waiting for Google", cancel: cancel)
    } else {
      switch account.signInStep {
      case .working: status = SignInLoadingRow("Signing in")
      case .failed(let message): status = errorRow(message)
      default:
        status = account.signedOutReason.map {
          TextRow($0, size: 12.5, color: .secondaryLabelColor).with { ViewAnchors.tag($0, "signin.reason") }
        }
      }
    }
    if let status { rows.append(.init(status, 14, overlay: true)) }
    return SignInColumn(rows: rows)
  }

  private func waiting(_ account: DewAccount, email address: String) -> SignInColumn {
    var rows = step("Check your email", "We sent a 6-digit code to **\(address)**. Type it here, or open the email's link in Dew. If it isn't in your inbox, look in spam.")
    rows.append(.init(SignInFieldRow(field: code, buttonID: "signin.codeSubmit", disabled: !codeComplete) { [weak self] in self?.submitCode() }, 20))
    if account.isSubmittingCode {
      rows.append(.init(SignInLoadingRow("Signing in"), 8))
    } else if let error = account.codeError {
      rows.append(.init(errorRow(error), 8))
    } else if account.codeResent {
      rows.append(.init(TextRow("We sent a new code.", size: 12.5, color: .secondaryLabelColor)
        .with { ViewAnchors.tag($0, "signin.codeResent") }, 8))
    }
    let mail = SignInButton(kind: .secondary, title: "Open Mail", symbol: "envelope.fill") { [weak self] in self?.openMail() }
    mail.tagE2E("signin.openMail")
    rows.append(.init(mail, 12))
    let resend = SignInLink(title: "Send a new code") { [weak self] in
      self?.code.value = ""
      Task { await account.resendCode() }
    }
    resend.tagE2E("signin.resend")
    let useOther: () -> Void = { [weak self] in
      self?.code.value = ""
      account.resetSignIn()
    }
    let back = SignInLink(title: "Use a different email", action: useOther)
    back.tagE2E("signin.back")
    let enabled = !account.isSubmittingCode
    for link in [resend, back] {
      link.alphaValue = enabled ? 1 : 0.5
      link.isEnabled = enabled
    }
    if enabled { cancelShortcut = useOther }
    rows.append(.init(SignInLinks(links: [resend, back]), 16))
    return SignInColumn(rows: rows)
  }

  /// Continuing as `email` opens another account's data in place, which stops the downloads in progress: the line that
  /// says so, nil when it doesn't switch or nothing downloads.
  private func downloadsStop(for email: String) -> String? {
    guard app.accountData?.signInOpensOtherData(email: email) == true else { return nil }
    return AlertCatalog.downloadsStop(app.activeDownloadCount)
  }

  private func confirmLink(_ account: DewAccount, email address: String) -> SignInColumn {
    let text: String
    if account.isSignedIn, let current = account.profile?.email, current.lowercased() != address.lowercased() {
      text = "A sign-in link for **\(address)** was opened. You're signed in as \(current); continuing switches accounts."
    } else {
      text = "A sign-in link for **\(address)** was opened. Only continue if you asked for this link."
    }
    var rows = step("Sign in to Dew?", text)
    if let line = downloadsStop(for: address) {
      rows.append(.init(TextRow(line, size: 14, color: .secondaryLabelColor).with { ViewAnchors.tag($0, "signin.downloadsStop") }, 8))
    }
    // A click, never ⏎, and only after a moment: the page that opened the link can't have it accepted for the user.
    let confirm = SignInButton(kind: .primary, title: "Sign in as \(address)") { [weak self] in
      guard let self, self.confirmEnabled else { return }
      Task { if await account.confirmPendingLink() { self.finishSignIn() } }
    }
    confirm.tagE2E("signin.confirmLink")
    confirm.isEnabledButton = confirmEnabled
    confirmButton = confirm
    rows.append(.init(confirm, 20))
    let dismissLink: () -> Void = { [weak self] in
      account.resetSignIn()
      guard let self else { return }
      if let close = self.close { close() } else if !account.isSignedIn || self.env.modals.modal == .signIn { self.env.modals.dismissCancelled() }
    }
    let cancel = SignInButton(kind: .secondary, title: "Cancel", action: dismissLink)
    cancel.tagE2E("signin.cancelLink")
    cancelShortcut = dismissLink
    rows.append(.init(cancel, 9))
    return SignInColumn(rows: rows)
  }

  private func askForName(_ account: DewAccount) -> SignInColumn {
    var rows = step("What should we call you?", "You're in. This name goes on your Dew account.")
    let hasName = !name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    rows.append(.init(SignInFieldRow(field: name, buttonID: "signin.nameSubmit", disabled: !hasName || account.isSavingName) { [weak self] in
      self?.submitName()
    }, 20))
    if account.isSavingName {
      rows.append(.init(SignInLoadingRow("Saving"), 8))
    } else if let error = account.nameError {
      rows.append(.init(errorRow(error), 8))
    }
    let skip = SignInLink(title: "Skip") { [weak self] in self?.skipName() }
    skip.tagE2E("signin.skipName")
    cancelShortcut = { [weak self] in self?.skipName() }
    rows.append(.init(skip, 16))
    return SignInColumn(rows: rows)
  }

  private func signedIn(_ profile: DewAccount.Profile) -> SignInColumn {
    let done: () -> Void = { [weak self] in
      guard let self else { return }
      if let close = self.close { close() } else { self.env.modals.dismiss() }
    }
    defaultShortcut = done
    var rows = step("You're signed in", profile.email.replacingOccurrences(of: "**", with: ""))
    let button = SignInButton(kind: .primary, title: "Done", action: done)
    button.tagE2E("signin.done")
    rows.append(.init(button, 20))
    return SignInColumn(rows: rows)
  }

  // MARK: Typing

  func controlTextDidChange(_ obj: Notification) {
    guard let field = obj.object as? NSTextField, let account else { return }
    // Only the arrow's graying follows the typing: the column isn't made again.
    if field === code.field {
      let digits = String(code.value.filter(\.isNumber).prefix(6))
      if digits != code.value { code.value = digits }
      (code.superview as? SignInFieldRow)?.disabled = digits.count != 6
      if digits.count == 6 { submitCode() }
    } else if field === name.field {
      let hasName = !name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      (name.superview as? SignInFieldRow)?.disabled = !hasName || account.isSavingName
    }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
    if control === email.field { continueWithEmail() } else if control === code.field { submitCode() } else if control === name.field { submitName() }
    return true
  }

  // MARK: Actions (`SignInModalView`'s)

  /// Mails the code and link. An empty field takes the focus instead.
  private func continueWithEmail() {
    guard let account else { return }
    let trimmed = email.value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard account.signInStep != .working, !providers.isWorking else { return }
    guard !trimmed.isEmpty else { return focus(email) }
    Task { await account.signIn(email: trimmed.lowercased()) }
  }

  private func submitName() {
    guard let account else { return }
    let trimmed = name.value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    Task { [weak self] in
      await account.continueSignIn(name: trimmed)
      if account.signInStep == .idle { self?.finishSignIn() }
    }
  }

  private func skipName() {
    guard let account else { return }
    account.skipName()
    finishSignIn()
  }

  private func submitCode() {
    guard let account, codeComplete, !account.isSubmittingCode else { return }
    let typed = code.value
    Task { [weak self] in
      await account.submitCode(typed)
      if account.codeError != nil { self?.code.value = "" }
      self?.finishIfSignedIn(account)
    }
  }

  /// Signed in: done, unless a new account is asked for its name first.
  private func finishIfSignedIn(_ account: DewAccount) {
    if account.isSignedIn, account.signInStep != .askForName, account.signInStep != .working { finishSignIn() }
  }

  private func signInWithApple() {
    guard let backend, let account else { return }
    providers.apple(config: backend.config, over: NSApp.keyWindow, embedded: false) { [weak self] result in
      switch result {
      case .success(let identity):
        Task {
          guard let nonce = identity.nonce else { return }
          await account.signInWithApple(idToken: identity.idToken, nonce: nonce, name: identity.name)
          self?.finishIfSignedIn(account)
        }
      case .failure(let error):
        account.reportSignInFailure(error)
      }
    }
  }

  private func signInWithGoogle() {
    guard let backend, let account else { return }
    Task { [weak self] in
      guard let self else { return }
      do {
        // Through Dew's server (it holds Dew's own Google web client and its secret, SignInModalView's).
        let grant = try await self.providers.google(config: backend.config, over: NSApp.keyWindow)
        await account.signInWithGoogle(grant)
        self.finishIfSignedIn(account)
      } catch {
        account.reportSignInFailure(error)
      }
    }
  }

  /// Signed in: a toast says so, unless setup follows in the card (on a Mac that hasn't been set up: an account the
  /// server routes through setup, whole or short, or a new one where it doesn't say): its first page says it, and the
  /// toast landed across the card's bottom edge.
  private func finishSignIn() {
    guard let backend else { return }
    if Self.postsSignedInToast(account: backend.account, app: app) {
      backend.toast?("Signed in to Dew", backend.account.profile?.email, "person.crop.circle.badge.checkmark", false)
    }
    if env.modals.modal == .signIn { env.modals.dismiss() }
    close?()  // over Settings: the card ends, Settings stays, and Account shows the signed-in account
  }

  /// Whether a sign-in says so with a toast (`SignInModalView.postsSignedInToast`): not when setup follows in the card
  /// (an account the server routes through setup, whole or short, or a new one where it doesn't say).
  static func postsSignedInToast(account: DewAccount, app: AppState?) -> Bool {
    let routed = account.setupRoute.map { $0 != .serverWithoutFlag } ?? false
    return !(app?.onboarding != nil && (routed || account.isNewAccount))
  }

  private func openMail() {
    guard let mailApp = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:")!) else { return }
    NSWorkspace.shared.openApplication(at: mailApp, configuration: NSWorkspace.OpenConfiguration())
  }

  /// In the app, the policy opens in a page of its own (signed out on first launch, the default browser), with the modal
  /// and Settings under it out of its way.
  private func openPrivacyPolicy() {
    env.context.createTab(url: DewURLs.privacyPolicy, options: TabOpenOptions())
    close?()
    env.modals.dismiss()
  }

  // MARK: A dropped link (`handleDrop`)

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

  // Pointer action: sign-in-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let backend, let account else { return false }
    let board = sender.draggingPasteboard
    guard let text = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.absoluteString ?? board.string(forType: .string) else {
      return false
    }
    // Taken whatever it is; only a sign-in link does anything.
    guard let link = DewMagicLink.parse(text: text, apiBase: backend.config.apiBase) else { return true }
    Task { [weak self] in
      guard await account.completeMagicLink(link), account.signInStep != .askForName else { return }
      self?.finishSignIn()
    }
    return true
  }

  // MARK: Layout

  /// The room under the card's top in its window (the modal layer sets it). Too short for the whole card (Dew's windows
  /// go down to 380 pt), the step shows on its own, without the logo and the footer, 24 pt above and below
  /// (`modalBody`'s `ViewThatFits`).
  var maxHeight: CGFloat? { didSet { if maxHeight != oldValue { needsLayout = true } } }
  private static let compactInset: CGFloat = 24
  private var compact: Bool { (maxHeight ?? .greatestFiniteMagnitude) < Self.height }

  override var fittingSize: NSSize {
    guard compact else { return NSSize(width: Self.width, height: Self.height) }
    return NSSize(width: Self.width, height: ceil((column?.height(width: Self.columnWidth) ?? 0) + 2 * Self.compactInset))
  }

  override func layout() {
    super.layout()
    glass.frame = bounds.insetBy(dx: 1, dy: 1)
    frost.frame = bounds.insetBy(dx: 1, dy: 1)
    outline.frame = bounds
    outline.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 17.5)
    outline.strokeColor = NSColor.labelColor.opacity(0.05).cgColor(in: effectiveAppearance)
    let x = Self.inset
    logo.isHidden = compact
    footer.isHidden = compact
    let ls = logo.fittingSize
    logo.frame = CGRect(x: x, y: Self.verticalInset, width: ls.width, height: ls.height)
    let fs = footer.fittingSize
    footer.frame = CGRect(x: x, y: bounds.height - Self.verticalInset - fs.height, width: Self.columnWidth, height: fs.height)
    // The middle, centered between the logo and the footer (the Spacers either side). The column's frame runs on down to
    // the footer: the status under the email (a provider's Cancel) is laid out below its rows and takes clicks there.
    if let column {
      let h = column.height(width: Self.columnWidth)
      let top = compact ? 0 : logo.frame.maxY, bottom = compact ? bounds.height : footer.frame.minY
      let scale = window?.backingScaleFactor ?? 2
      let y = compact ? Self.compactInset : Pixel.round(top + max(24, (bottom - top - h) / 2), scale: scale)
      column.frame = CGRect(x: x, y: y, width: Self.columnWidth, height: max(h, bottom - y))
    }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

// MARK: - The column's pieces

/// A view of the modal's column that knows its size at a width (at most that width).
@MainActor
protocol SignInModalPiece: NSView {
  func size(for width: CGFloat) -> CGSize
}

/// `Text`: one line at its own width (`.line`), centered lines across the column (`.multilineTextAlignment(.center)`), or
/// leading lines at their own width (`.block`).
@MainActor
private final class SignInModalText: NSView, SignInModalPiece {
  enum Mode { case line, centered, block }

  private let label: NSTextField
  private let mode: Mode
  private let text: NSAttributedString

  /// On one line, cut with an ellipsis (`SignInModal.maxHeight`): a wrapping text's only.
  var compressed = false {
    didSet {
      guard compressed != oldValue, mode != .line else { return }
      // The break mode in the string's paragraph style: set on the label, an attributed string drops it.
      let string = NSMutableAttributedString(attributedString: text)
      string.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: string.length)) { value, range, _ in
        let style = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.lineBreakMode = compressed ? .byTruncatingTail : .byWordWrapping
        // Cut at the text's own spacing, with no tightening. Left unset, the cell still tightened the line to fit:
        // "…, and use Dew A…" drew as "…, and use Dew Agent." (macOS 26.6.2).
        style.tighteningFactorForTruncation = 0
        string.addAttribute(.paragraphStyle, value: style, range: range)
      }
      label.maximumNumberOfLines = compressed ? 1 : 0
      label.lineBreakMode = compressed ? .byTruncatingTail : .byWordWrapping
      label.attributedStringValue = string
      needsLayout = true
    }
  }

  init(_ text: NSAttributedString, mode: Mode) {
    self.mode = mode
    self.text = text
    label = mode == .line ? Label(labelWithString: "") : WrapLabel(wrappingLabelWithString: "")
    super.init(frame: .zero)
    label.isSelectable = false
    label.alignment = mode == .centered ? .center : .left
    if mode == .line {
      label.lineBreakMode = .byTruncatingTail
      label.maximumNumberOfLines = 1
    }
    label.attributedStringValue = text
    addSubview(label)
  }

  convenience init(_ string: String, font: NSFont, color: NSColor, mode: Mode) {
    self.init(SignInModalText.rich([(string, false)], font: font, color: color, centered: mode == .centered), mode: mode)
  }

  /// Runs of text, the bold ones in the bold face (`**…**` in a `LocalizedStringKey`).
  static func rich(_ runs: [(String, Bool)], font: NSFont, color: NSColor, centered: Bool) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = centered ? .center : .left
    paragraph.lineBreakMode = .byWordWrapping
    let out = NSMutableAttributedString()
    for (text, bold) in runs {
      out.append(NSAttributedString(string: text, attributes: [
        // text-size: `font` is already at the Text size; its bold twin at the same points.
        .font: bold ? NSFont.systemFont(ofSize: font.pointSize, weight: .bold) : font, .foregroundColor: color, .paragraphStyle: paragraph,
      ]))
    }
    return out
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func size(for width: CGFloat) -> CGSize {
    switch mode {
    case .line:
      let s = label.intrinsicContentSize
      // The font's whole line, rounded up; the cell rounds it down (title2 semibold: 20.02 pt, 21 here, 20 in the
      // cell's, which put every row under the welcome card's title a pixel high).
      let font = (text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil) ?? label.font ?? DewType.font(13)
      return CGSize(width: min(width, s.width - 4), height: max(ceil(s.height), ceil(font.ascender - font.descender + font.leading)))
    case .centered:
      label.preferredMaxLayoutWidth = width
      return CGSize(width: width, height: ceil(label.intrinsicContentSize.height))
    case .block where compressed:
      label.preferredMaxLayoutWidth = width
      return CGSize(width: min(width, ceil(label.attributedStringValue.size().width) + 1), height: ceil(label.intrinsicContentSize.height))
    case .block:
      let w = min(width, ceil(label.attributedStringValue.size().width) + 1)
      label.preferredMaxLayoutWidth = w
      return CGSize(width: w, height: ceil(label.intrinsicContentSize.height))
    }
  }

  override func layout() {
    super.layout()
    if mode != .line { label.preferredMaxLayoutWidth = bounds.width }
    // The cell draws its text 2 pt in: framed 2 pt out on each side, the text starts at the row's edge.
    label.frame = CGRect(x: -2, y: 0, width: bounds.width + 4, height: bounds.height)
    // Cut to one line, the cell lays its text out 4 pt in on each side, not 2: framed 4 pt wider still, so it cuts at
    // the column's width ("…, and use Dew A…" at 372 pt; "…use Dew…" in a frame only 4 pt wider).
    if compressed { label.frame = CGRect(x: -4, y: 0, width: bounds.width + 8, height: bounds.height) }
    // Centered lines: framed as wide as the widest line, centered, on the pixel grid, else every line sat half a pixel
    // left whenever that width counts up to an odd number.
    if mode == .centered, !compressed {
      label.frame = PromptCard.centeredTextFrame(label.attributedStringValue, column: bounds.width, center: bounds.width / 2, y: 0,
                                                    height: bounds.height)
    }
  }
}

/// `Label(message, systemImage: "exclamationmark.triangle.fill")` in one color: the symbol at the font's size, 5 pt
/// before the text, which wraps leading. The sign-in card's error lines too.
@MainActor
final class SignInModalLabel: NSView, SignInModalPiece {
  private static let gap: CGFloat = 5
  private let icon = StillLayer()
  private let text = WrapLabel(wrappingLabelWithString: "")
  private let font: NSFont
  private let color: NSColor

  init(_ message: String, font: NSFont, color: NSColor) {
    self.font = font
    self.color = color
    super.init(frame: .zero)
    wantsLayer = true
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    text.isSelectable = false
    text.attributedStringValue = SignInModalText.rich([(message, false)], font: font, color: color, centered: false)
    addSubview(text)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func glyph() -> SymbolImages.Rendered? {
    SymbolImages.image("exclamationmark.triangle.fill", pointSize: font.pointSize, color: color, appearance: effectiveAppearance,
                      scale: window?.backingScaleFactor ?? 2)
  }

  private func measure(_ width: CGFloat) -> (glyph: CGSize, text: CGSize) {
    let g = glyph()?.size ?? .zero
    let room = max(0, width - g.width - Self.gap)
    let tw = min(room, ceil(text.attributedStringValue.size().width) + 1)
    text.preferredMaxLayoutWidth = tw
    return (g, CGSize(width: tw, height: ceil(text.intrinsicContentSize.height)))
  }

  func size(for width: CGFloat) -> CGSize {
    let m = measure(width)
    return CGSize(width: m.glyph.width + Self.gap + m.text.width, height: max(m.glyph.height, m.text.height))
  }

  override func layout() {
    super.layout()
    let m = measure(bounds.width)
    if let g = glyph() {
      icon.contents = g.image
      icon.contentsScale = g.scale
    }
    // On one line, both centered; on more, the symbol on the first line.
    let line = ceil(font.ascender - font.descender + font.leading)
    let iconY = m.text.height > line * 1.5 ? max(0, (line - m.glyph.height) / 2) : (bounds.height - m.glyph.height) / 2
    icon.frame = CGRect(x: 0, y: iconY, width: m.glyph.width, height: m.glyph.height)
    text.frame = CGRect(x: m.glyph.width + Self.gap - 2, y: m.text.height > line * 1.5 ? 0 : (bounds.height - m.text.height) / 2,
                        width: m.text.width + 4, height: m.text.height)
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }
}

/// `LoadingEllipsisText` in a font: the words in gray with one to three dots, a dot more every 0.4 s (its width follows
/// the dots).
@MainActor
final class SignInModalLoading: NSView, SignInModalPiece {
  private let label = Label(labelWithString: "")
  private let text: String
  private var timer: Timer?
  /// How far up a new dot lays the rows out again: to the modal by default; the card's loading line only itself.
  var relayoutsUpTo: (NSView) -> Bool = { $0 is SignInModal }

  init(text: String, font: NSFont) {
    self.text = text
    super.init(frame: .zero)
    label.font = font
    label.textColor = .secondaryLabelColor
    addSubview(label)
    tick()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func size(for width: CGFloat) -> CGSize {
    let s = label.intrinsicContentSize
    return CGSize(width: min(width, s.width - 4), height: ceil(s.height))
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    timer?.invalidate()
    timer = nil
    guard window != nil else { return }
    tick()
    timer = Timer.scheduledTimer(timeInterval: 0.4, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
  }

  @objc private func tick() {
    let count = Int(Date().timeIntervalSinceReferenceDate / 0.4) % 4
    let next = text + String(repeating: ".", count: count)
    guard next != label.stringValue else { return }
    label.stringValue = next
    // The rows around it place it again (up to the modal, not past it).
    var view: NSView? = self
    while let v = view {
      v.needsLayout = true
      if relayoutsUpTo(v) { break }
      view = v.superview
    }
  }

  override func layout() {
    super.layout()
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: (bounds.height - s.height) / 2, width: s.width, height: s.height)
  }
}
