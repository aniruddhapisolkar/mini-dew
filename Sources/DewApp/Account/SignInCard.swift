import AppKit
import DewCore

/// The signed-out window (`SignInCard`): the window is the card, 940 × 560 of glass. The left column (310 pt, 34 pt in,
/// 30 above and below): the logo 37 pt down, the ways to sign in (or the email's step) in the middle, the footer at the
/// bottom; the app on the right, 20 pt in. A dropped sign-in link signs in.
///
/// The first-launch intro (`SignInIntro`) plays on the card: its glass, Get started, the logo and "Dew" typing in, the
/// line typing in and gliding to its place with its spark, the ways to sign in and the footer coming in.
///
/// Continue with Apple opens Apple's page on the card, in the app's place on the right (rounded 12 pt, a 1 pt primary 8
/// % line inside its edge).
@MainActor
final class SignInCard: NSView, NSTextFieldDelegate {
  static let columnWidth: CGFloat = 310
  /// The arrow's and the main actions' fill: the design system's mandarin; what sits on it, the static background.
  static var accent: NSColor { BrandColor.mandarin.nsColor }
  static var onAccent: NSColor { .staticBackground }

  private let app: AppState
  private let glass: SignInIntroGlass
  /// The app on the right (`SignInAppPreview`): it sizes itself in its slot and follows the intro.
  private let preview: SignInAppPreview
  /// Apple's page in the preview's place while it signs in (`WelcomeAppleWebView`).
  private var applePage: ApplePage?
  /// The intro's Get started, over the card, and the card-at-rest mark over everything (`SignInWelcomeReady`).
  private let welcomeButton: SignInWelcomeButton
  /// The intro's end was told to Accessibility (`applyIntro`).
  private var toldIntroEnded = false
  private let welcomeReady: SignInWelcomeReady
  /// The intro's moment (`SignInIntroScope`, while in a window); `.shown` when none plays.
  private var introScope: SignInIntroScope?
  private var intro = SignInCardReveal.shown
  private weak var introModel: SignInIntroModel?
  private let logo = SignInLogo()
  private let footer = SignInFooter()
  private var column: NSView?
  private var columnKey = ""
  private let providers = SignInProviders()
  private var observation: StateObservation?
  // The fields keep what's typed across the steps.
  private let email = SignInField(placeholder: "Email", contentType: .emailAddress)
  private let code = SignInField(placeholder: "6-digit code", size: 15, weight: .medium, design: .monospaced,
                                 contentType: .oneTimeCode)
  private let name = SignInField(placeholder: "Your name")
  private var confirmEnabled = false
  /// Esc while the card is in its window: the step's `.keyboardShortcut(.cancelAction)` button.
  private var escMonitor: Any?
  /// The window's corner radius and Apple's sign-in page, as last read (layout reads these, not the `@Observable`
  /// layout state and providers).
  private var cornerRadius: CGFloat = 0
  private var shownAppleWebView: NSView?
  private var cornerObservation: StateObservation?
  /// "Skip for now" under the email (or "Not now" when setup's Sync asked for an account): it comes in with the footer.
  private weak var skipRow: NSView?
  /// The accounts whose data is on this Mac (`AccountData.storedAccounts`), the open data's own first: the welcome
  /// shows them as a list (`SignInAccountList`) until "Use another account" (`showsOtherWays`).
  private var storedAccounts: [AccountDataFolders.StoredAccount] = []
  /// This Mac's own data, used without an account (`AccountData.thisMac`): a row after the accounts only while the card
  /// is over an account's data (a session the server ended). Over this Mac's own data Skip for now is that way, so the
  /// row and Skip never show together.
  private var thisMac: AccountDataFolders.ThisMacData?
  private var showsOtherWays = false
  /// The row whose sign-in is under way (it spins; every row waits), until the sign-in ends.
  private var busyFolder: String?
  /// A Remove from this Mac under way: its row spins, and no row signs in or removes until it's done.
  private var removingFolder: String?
  private var wasWorking = false
  private weak var accountList: SignInAccountList?
  /// Remove from this Mac's question, over the card.
  private var question: SignInQuestionLayer?
  private var removeError: String?
  /// The first-launch intro played on this card: its end stays the usual ways to sign in (design rule P4), never the
  /// list.
  private var introPlayed = false

  /// Developer mode's Replay intro (`IntroReplay`): the card a first launch ends on, always the usual ways to sign in,
  /// with no account behind it (it reads and changes nothing of the account or this Mac's stored ones). Its controls
  /// end the replay (this) and never sign in. Nil: the real card.
  private let replayEnd: (() -> Void)?

  private var backend: DewBackend? { app.commandSystem?.env.backend }
  private var account: DewAccount? { replayEnd == nil ? backend?.account : nil }

  init(app: AppState, replayEnd: (() -> Void)? = nil) {
    self.app = app
    self.replayEnd = replayEnd
    glass = SignInIntroGlass(app: app)
    preview = SignInAppPreview(app: app)
    welcomeButton = SignInWelcomeButton(app: app)
    welcomeReady = SignInWelcomeReady(app: app)
    super.init(frame: .zero)
    wantsLayer = true
    // In the window's corners (`SignInCard`'s `clipShape`).
    layer?.masksToBounds = true
    layer?.cornerCurve = .continuous
    addSubview(glass)
    addSubview(preview)
    addSubview(logo)
    addSubview(footer)
    addSubview(welcomeButton)
    addSubview(welcomeReady)
    ViewAnchors.tag(self, "signin.welcomeWindow")
    for field in [email, code, name] { field.field.delegate = self }
    AccessibilityFixes.setIdentifier("signin.email", on: email.field)
    AccessibilityFixes.setIdentifier("signin.code", on: code.field)
    AccessibilityFixes.setIdentifier("signin.name", on: name.field)
    // The wells' E2E frames (`SignInFieldRow`'s `fieldID`, on the well round the field).
    ViewAnchors.tag(email, "signin.email")
    ViewAnchors.tag(code, "signin.code")
    ViewAnchors.tag(name, "signin.name")
    // Pointer action: sign-in-drop
    if replayEnd == nil { registerForDraggedTypes([.URL, .string]) }
    if case .failed = account?.signInStep { account?.resetSignIn() }
    introPlayed = app.signInIntroModel != nil
    if replayEnd == nil { loadStoredAccounts() }
    observation = StateObservation(read: { [weak self] in
      guard let self, let account = self.account else { return }
      _ = account.signInStep
      _ = account.isSignedIn
      _ = account.signedOutReason
      _ = account.isSubmittingCode
      _ = account.codeError
      _ = account.codeResent
      _ = account.isSavingName
      _ = account.nameError
      _ = self.providers.isWorking
      _ = self.providers.isWaitingForSafari
      _ = self.providers.appleWebView
    }, changed: { [weak self] _ in self?.rebuild() })
    rebuild()
    // A Text size change makes the step's column again at the new size (its rows' fonts are made with it).
    DewType.observe(self) { [weak self] in
      self?.columnKey = ""
      self?.rebuild()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    introScope?.cancel()
    introScope = nil
    if let escMonitor { NSEvent.removeMonitor(escMonitor) }
    escMonitor = nil
    cornerObservation?.cancel()
    cornerObservation = nil
    guard window != nil else { return }
    cornerRadius = app.layout.windowCornerRadius
    needsLayout = true
    cornerObservation = StateObservation(value: { [weak self] in self?.app.layout.windowCornerRadius ?? 0 }, changed: { [weak self] _ in
      guard let self else { return }
      self.cornerRadius = self.app.layout.windowCornerRadius
      self.needsLayout = true
    })
    // Esc anywhere in the window, not only from a field's editor (the link step has no field): "Use a different email",
    // the link's Cancel, the name's Skip (each `.keyboardShortcut(.cancelAction)`).
    escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      // The question over the card takes its own keys (`PromptCard`).
      guard let self, event.window === self.window, self.question == nil, event.significantModifiers.isEmpty else { return event }
      if event.isEscapeKey { return self.cancelStep() ? nil : event }
      return self.listKey(event) ? nil : event
    }
    introScope = SignInIntroScope(app: app) { [weak self] reveal, model in
      guard let self else { return }
      self.intro = reveal
      self.introModel = model
      if model != nil, !self.introPlayed {
        self.introPlayed = true
        self.rebuild()
      }
      self.applyIntro()
    }
  }

  /// In the intro only its Get started takes a click (the rest is still out of sight).
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    guard !intro.isComplete else { return hit }
    return hit.flatMap { $0.isDescendant(of: welcomeButton) ? $0 : nil }
  }

  /// In the intro only its Get started is a screen reader's: the fields under the intro would be read out unseen
  /// (SignInCard's `.accessibilityHidden(!reveal.isComplete)` with the button over it).
  override func accessibilityChildren() -> [Any]? {
    guard !intro.isComplete else { return super.accessibilityChildren() }
    // Nothing until the button shows (it's in the tree from `shown > 0.001`).
    return welcomeButton.isHidden ? [] : [welcomeButton]
  }

  /// The card's parts as far in as the intro has brought them (SignInCard's `signInIntroInkShadow`, `signInIntroGlide`
  /// and `signInReveal`): the logo and the welcome's line glide in, the footer comes in.
  private func applyIntro() {
    // The sign-in's buttons and field are a screen reader's from the intro's end: told once the card has its finished
    // reveal (its layoutChanged, posted here so VoiceOver reads the card as it now is).
    if intro.isComplete, !toldIntroEnded {
      toldIntroEnded = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        NSAccessibility.post(element: self.window ?? self, notification: .layoutChanged)
      }
    }
    let rows = columnKey.hasPrefix("welcome") ? column?.subviews ?? [] : []
    let title = rows.first { $0 is SignInWelcomeTitle }
    let titleFrame = title.map { SignInReveal.frameInCard($0, card: self) } ?? .zero
    SignInReveal.applyInkShadow(reveal: intro, to: logo)
    SignInReveal.applyGlide(.name, reveal: intro, model: introModel, frame: SignInReveal.frameInCard(logo, card: self),
                                titleFrame: titleFrame, to: logo)
    if let title {
      SignInReveal.applyInkShadow(reveal: intro, to: title)
      SignInReveal.applyGlide(.title, reveal: intro, model: introModel, frame: titleFrame, titleFrame: titleFrame, to: title)
    }
    SignInReveal.apply(.footer, reveal: intro, to: footer)
    if let skipRow, columnKey.hasPrefix("welcome") {
      if skipRow.layer == nil { skipRow.wantsLayer = true }
      SignInReveal.apply(.footer, reveal: intro, to: skipRow)
    }
    // The letters typing in, their ink, "home" dropping to its line, "Dew" beside the mark, the spark's strokes.
    logo.showIntro(intro)
    (title as? SignInWelcomeTitle)?.showIntro(intro)
    // Google, Apple, "or" and the email (`cardActions`), one after another; the filled ones (Apple's, the email's arrow)
    // never blurred.
    let buttons = rows.compactMap { $0 as? SignInButton }
    if buttons.count >= 2 {
      buttons[0].introReveal = intro.state(.button(0, filled: false))
      buttons[1].introReveal = intro.state(.button(1, filled: true))
    }
    for (view, part) in [(rows.first { $0 is SignInOrDivider }, IntroPart.button(2, filled: false)),
                         (rows.first { $0 is SignInFieldRow }, IntroPart.button(3, filled: true))] {
      guard let view else { continue }
      if view.layer == nil { view.wantsLayer = true }
      SignInReveal.apply(part, reveal: intro, to: view)
    }
  }

  override func removeFromSuperview() {
    providers.cancel()
    if case .failed = account?.signInStep { account?.resetSignIn() }
    if case .confirmLink = account?.signInStep { account?.resetSignIn() }
    super.removeFromSuperview()
  }

  // MARK: The column

  private var working: Bool { account?.signInStep == .working || providers.isWorking }

  private func rebuild() {
    if shownAppleWebView !== providers.appleWebView {
      shownAppleWebView = providers.appleWebView
      needsLayout = true
    }
    guard let account else {
      if replayEnd != nil { return setColumn(key: "welcome replay", welcome(nil)) }
      setColumn(key: "none", SignInColumn(rows: [.init(TextRow("Dew isn't available in this build.", size: 14,
                                                                          color: .secondaryLabelColor), 0)]))
      return
    }
    // A sign-in from a row has ended (or never started): its row stops spinning.
    if working { wasWorking = true } else if wasWorking {
      wasWorking = false
      busyFolder = nil
    }
    switch account.signInStep {
    case .waitingForCode(let address): setColumn(key: "code \(address) \(account.isSubmittingCode) \(account.codeError ?? "") \(account.codeResent)", waiting(account, email: address))
    case .confirmLink(let address, _): setColumn(key: "link \(address)", confirmLink(account, email: address))
    case .askForName: setColumn(key: "name \(account.isSavingName) \(account.nameError ?? "")", askForName(account))
    case _ where showsList:
      setColumn(key: "accounts \(working) \(String(describing: account.signInStep)) \(providers.isWaitingForSafari) \(providers.appleWebView != nil) \(account.signedOutReason ?? "") \(busyFolder ?? "") \(removingFolder ?? "") \(storedAccounts.map(\.folderName)) \(thisMac?.folderName ?? "") \(removeError ?? "")",
                accounts(account))
    default:
      setColumn(key: "welcome \(working) \(String(describing: account.signInStep)) \(providers.isWaitingForSafari) \(providers.appleWebView != nil) \(account.signedOutReason ?? "") \(setupAsk ?? "") \(listAvailable)",
                welcome(account))
    }
  }

  /// The step's column, made only when what it shows changed (`key`): making it moves the step's field into it (out of the
  /// window, which takes the keyboard from it), so a column made and then not used took the field off the card.
  private func setColumn(key: String, _ make: @autoclosure () -> NSView) {
    guard key != columnKey else { return }
    // Before the new column takes the field: who has the keyboard, and where the caret is in it.
    let editor = window?.firstResponder as? NSText
    let editing = editor?.delegate as? NSTextField
    let selection = editor?.selectedRange
    let view = make()
    columnKey = key
    column?.removeFromSuperview()
    column = view
    addSubview(view, positioned: .below, relativeTo: welcomeButton)
    needsLayout = true
    layoutSubtreeIfNeeded()
    applyIntro()
    // The field that had the keyboard keeps it, its caret where it was: taking the keyboard again selects all of a
    // field's text, and the next key typed replaced it.
    if let editing, editing.isDescendant(of: view), editing.currentEditor() == nil, window?.makeFirstResponder(editing) == true,
       let selection, let restored = editing.currentEditor() {
      let length = (editing.stringValue as NSString).length
      let location = min(selection.location, length)
      restored.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
    }
  }

  /// The usual ways to sign in; with no `account`, the replay's (`replayEnd`): each control ends the replay.
  private func welcome(_ account: DewAccount?) -> NSView {
    let working = self.working
    func act(_ signIn: @escaping (SignInCard, DewAccount) -> Void) -> () -> Void {
      { [weak self] in
        guard let self else { return }
        if let account { signIn(self, account) } else { self.replayEnd?() }
      }
    }
    let google = SignInButton(kind: .google, title: "Continue with Google", image: Bundle.main.image(forResource: "google")
                                    ?? DewImage.nsImage(named: "google"), action: act { $0.signInWithGoogle($1) })
    google.isEnabledButton = !working
    google.tagE2E("signin.google")
    let apple = SignInButton(kind: .apple, title: "Continue with Apple", symbol: "applelogo", action: act { $0.signInWithApple($1) })
    apple.isEnabledButton = !working
    apple.tagE2E("signin.apple")
    email.isEnabled = !working
    let field = SignInFieldRow(field: email, buttonID: "signin.continueEmail", disabled: working, submit: act { $0.continueWithEmail($1) })
    // Setup's Sync asked for an account: what it's for instead of the welcome (no intro plays then).
    let setupAsk = account == nil ? nil : self.setupAsk
    var rows: [SignInColumn.Row] = setupAsk.map { step("Sign in to Dew", $0) } ?? [.init(SignInWelcomeTitle(), 0)]
    rows += [.init(google, 26), .init(apple, 9), .init(SignInOrDivider(), 9 + 2), .init(field, 9 + 2)]
    // From the list ("Use another account"): Back to it at the start of Skip's line.
    var back: SignInLink?
    if listAvailable {
      back = SignInLink(title: "Back", size: SignInField.fontSize) { [weak self] in self?.backToList() }
      back?.tagE2E("signin.backToAccounts")
    }
    if let account { rows += statusRows(account, back: back) }
    return SignInColumn(rows: rows)
  }

  /// The accounts on this Mac (`SignInAccountList`) under "welcome back", in the usual ways' place.
  private func accounts(_ account: DewAccount) -> NSView {
    let working = self.working
    let open = app.accountData?.folderName
    let list = SignInAccountList(accounts: storedAccounts, thisMac: thisMac, busy: busyFolder ?? removingFolder,
                                 enabled: !working && removingFolder == nil,
                                 removable: { $0.folderName != open },
                                 choose: { [weak self] in self?.choose($0, account: account) },
                                 remove: { [weak self] in self?.askToRemove($0) },
                                 openThisMac: { [weak self] in self?.openThisMac() },
                                 removeThisMac: { [weak self] in self?.askToRemoveThisMac() },
                                 another: { [weak self] in self?.useAnotherAccount() })
    accountList = list
    var rows: [SignInColumn.Row] = [.init(SignInWelcomeTitle(words: ["welcome", "back"]), 0), .init(list, 24)]
    if let removeError {
      rows.append(.init(SignInModalLabel(removeError, font: DewType.font(12.5), color: .alert).with { ViewAnchors.tag($0, "signin.removeError") },
                        14, overlay: true))
    }
    rows += statusRows(account, back: nil)
    return SignInColumn(rows: rows)
  }

  /// Under the ways to sign in (or the list), over the space below: what's under way, what went wrong or why the account
  /// was signed out, with Skip for now at the line's end, and `back` at its start.
  private func statusRows(_ account: DewAccount, back: SignInLink?) -> [SignInColumn.Row] {
    var rows: [SignInColumn.Row] = []
    // What's under way, what went wrong, or why the account was signed out: 14 pt under the email (over the space below).
    let status: NSView?
    if providers.isWorking {
      // `HStack(spacing: 10) { LoadingEllipsisText(…); Button("Cancel") }`: the dots tick, Cancel beside the words.
      let cancel = SignInLink(title: "Cancel") { [weak self] in self?.providers.cancel() }
      cancel.tagE2E("signin.cancelProvider")
      status = SignInLoadingRow(providers.isWaitingForSafari ? "Finish signing in with Apple in Safari" : providers.appleWebView != nil
                                      ? "Finish signing in with Apple" : "Waiting for Google", cancel: cancel)
    } else {
      switch account.signInStep {
      case .working: status = SignInLoadingRow("Signing in")
      case .failed(let message):
        status = SignInModalLabel(message, font: DewType.font(12.5), color: .alert).with { ViewAnchors.tag($0, "signin.error") }
      default:
        status = account.signedOutReason.map {
          TextRow($0, size: 12.5, color: .secondaryLabelColor).with { ViewAnchors.tag($0, "signin.reason") }
        }
      }
    }
    // "Skip for now" 16 pt under the email, over the space below like the status (nothing above moves, so the intro's
    // glide lands where it always did). Not while something's under way; beside an error or a signed-out reason, at the
    // line's end, so a failed sign-in never takes the way past the card away.
    let underWay = providers.isWorking || account.signInStep == .working
    // Skip opens no account's data only (`AppServices.requiresSignIn`): an account's folder left open keeps the card.
    let canGoOn = setupAsk != nil || account.accountData?.ownerID == nil
    if underWay {
      if let status { rows.append(.init(status, 14, overlay: true)) }
    } else if !canGoOn {
      if let status { rows.append(.init(status, 14, overlay: true)) }
      if let back { rows.append(.init(back, status == nil ? 16 : 8, overlay: true)) }
    } else {
      // Skip: straight into setup, signed out (the account is only for AI and Sync). Not now: AI and Sync off, and
      // setup goes on past Sync.
      let asked = setupAsk != nil
      // The email's own size (14 pt), so it reads.
      let link = SignInLink(title: asked ? "Not now" : "Skip for now", size: SignInField.fontSize) { [weak self] in
        guard let self else { return }
        self.providers.cancel()
        if asked { self.app.onboarding?.declineAccount() } else { self.app.services.signInSkipped = true }
      }
      link.tagE2E(asked ? "signin.notNow" : "signin.skip")
      if let back {
        if let status { rows.append(.init(status, 14, overlay: true)) }
        let line = SignInStatusLinkRow(status: back, link: link)
        skipRow = line
        rows.append(.init(line, status == nil ? 16 : 8, overlay: true))
      } else if let status {
        skipRow = link
        rows.append(.init(SignInStatusLinkRow(status: status, link: link), 14, overlay: true))
      } else {
        skipRow = link
        rows.append(.init(link, 16, overlay: true))
      }
    }
    return rows
  }

  // MARK: The accounts on this Mac

  /// The list is there to go back to: accounts are stored here, no intro played, setup isn't asking for an account.
  private var listAvailable: Bool { !storedAccounts.isEmpty && !introPlayed && setupAsk == nil }
  private var showsList: Bool { listAvailable && !showsOtherWays }

  private func loadStoredAccounts() {
    guard let data = app.accountData else { return storedAccounts = [] }
    let all = data.storedAccounts
    // A session the server ended keeps its account's own data open under the card: that account first.
    storedAccounts = all.filter { $0.folderName == data.folderName } + all.filter { $0.folderName != data.folderName }
    thisMac = data.ownerID != nil ? data.thisMac.flatMap { $0.folderName == data.folderName ? nil : $0 } : nil
  }

  /// This Mac's row: its own data opens, signed out, as after Skip for now there. The skip goes into that folder's own
  /// settings (where `AppServices` reads it once it's open), then the plain switch (Log out's would show the card).
  private func openThisMac() {
    guard !working, question == nil, removingFolder == nil, account?.isSignedIn != true, let data = app.accountData, let thisMac,
          let delegate = NSApp.delegate as? AppDelegate else { return }
    removeError = nil
    let settings = data.folders.folderURL(thisMac.folderName).appendingPathComponent(AccountDataFolders.settingsFileName)
    UserDefaults(suiteName: settings.standardizedFileURL.path)?.set(true, forKey: AppServices.signInSkippedKey)
    delegate.switchAccountData()
  }

  /// A row: that account's sign-in, the way it last signed in, its address already chosen. Whatever account the
  /// sign-in returns is what opens (`AccountData.place`).
  private func choose(_ stored: AccountDataFolders.StoredAccount, account: DewAccount) {
    guard !working, question == nil else { return }
    removeError = nil
    switch stored.signInMethod {
    case .email?:
      busyFolder = stored.folderName
      email.value = stored.email
      continueWithEmail(account)
    case .google?:
      busyFolder = stored.folderName
      signInWithGoogle(account)
    case .apple?:
      busyFolder = stored.folderName
      signInWithApple(account)
    default:
      // Not known how (a folder from before the list): the usual ways, the address filled in.
      email.value = stored.email
      showsOtherWays = true
      rebuild()
      DispatchQueue.main.async { [weak self] in self?.focus(self?.email) }
    }
    rebuild()
  }

  private func useAnotherAccount() {
    guard !working else { return }
    removeError = nil
    email.value = ""
    showsOtherWays = true
    rebuild()
  }

  private func backToList() {
    guard !working else { return }
    providers.cancel()
    if case .failed = account?.signInStep { account?.resetSignIn() }
    showsOtherWays = false
    rebuild()
  }

  /// ↑/↓ and Return in the list.
  private func listKey(_ event: NSEvent) -> Bool {
    // Not while a sign-in runs (Apple's page may be in the card, and takes the arrows) or a removal does.
    guard intro.isComplete, columnKey.hasPrefix("accounts"), !working, applePage == nil, removingFolder == nil, let accountList else { return false }
    switch event.keyCode {
    case 125: accountList.moveKeyed(by: 1)
    case 126: accountList.moveKeyed(by: -1)
    case 36, 76: return accountList.pressKeyed()
    default: return false
    }
    return true
  }

  /// Remove from this Mac (a row's ⋯): asked first, over the card.
  private func askToRemove(_ stored: AccountDataFolders.StoredAccount) {
    guard question == nil, !working, removingFolder == nil, let data = app.accountData, stored.folderName != data.folderName else { return }
    // What the folder says about sync, and whether iCloud Keychain has the account's key (read only): the question warns
    // when this Mac's copy, which Remove deletes, may be the only one.
    let sync = data.folders.storedSync(folderNamed: stored.folderName)
    var iCloudKeyID: String?
    if sync.sealedKeyID != nil, let keys = syncKeyStore {
      iCloudKeyID = (try? keys.loadSynced(account: SyncKey.account(userID: stored.accountID)))?.id
    }
    let card = PromptCard(app: app, title: RemoveFromMac.title, iconSpec: .symbol("trash.fill"), iconColor: .mildDanger,
                          text: nil,
                          buttons: [
                            PromptCard.Button(title: "Cancel", role: .cancelAction, testID: "signin.removeCancel") { [weak self] in self?.dismissQuestion() },
                            PromptCard.Button(title: "Remove", role: .mildDanger, testID: "signin.removeConfirm") { [weak self] in
                              self?.remove(folder: stored.folderName, named: stored.email)
                            },
                          ],
                          // The words as the card's content, which measures as it draws (`SignInQuestionText`): as its
                          // text, a long question lost its last line.
                          content: SignInQuestionText(RemoveFromMac.text(email: stored.email, sync: sync, iCloudKeyID: iCloudKeyID)),
                          contentSpacing: 18, keyRowAlways: false, identifier: "modal.dialog")
    let layer = SignInQuestionLayer(app: app, card: card) { [weak self] in self?.dismissQuestion() }
    addSubview(layer, positioned: .below, relativeTo: welcomeButton)
    question = layer
    needsLayout = true
  }

  /// Remove from this Mac on This Mac's row: asked first, over the card. Nothing about sync (no account), and no Keychain
  /// step after it.
  private func askToRemoveThisMac() {
    guard question == nil, !working, removingFolder == nil, let thisMac, thisMac.folderName != app.accountData?.folderName else { return }
    let card = PromptCard(app: app, title: RemoveFromMac.title, iconSpec: .symbol("trash.fill"), iconColor: .mildDanger,
                          text: nil,
                          buttons: [
                            PromptCard.Button(title: "Cancel", role: .cancelAction, testID: "signin.removeCancel") { [weak self] in self?.dismissQuestion() },
                            PromptCard.Button(title: "Remove", role: .mildDanger, testID: "signin.removeConfirm") { [weak self] in
                              self?.remove(folder: thisMac.folderName, named: "this Mac's data")
                            },
                          ],
                          content: SignInQuestionText(RemoveFromMac.thisMacText),
                          contentSpacing: 18, keyRowAlways: false, identifier: "modal.dialog")
    let layer = SignInQuestionLayer(app: app, card: card) { [weak self] in self?.dismissQuestion() }
    addSubview(layer, positioned: .below, relativeTo: welcomeButton)
    question = layer
    needsLayout = true
  }

  private func dismissQuestion() {
    question?.removeFromSuperview()
    question = nil
  }

  /// Where this launch keeps sync keys (`BackendWiring.syncKeyStore`): live sync's, or the same kind made for the card.
  private var syncKeyStore: (any SyncKeyStore)? {
    app.liveSync?.keyStore ?? (NSApp.delegate as? AppDelegate).map { AppDelegate.syncKeyStore(options: $0.options) }
  }

  /// Takes the account's folder away (`AccountDataFolders.removeAccount`: one rename, here), then deletes it, its
  /// website data, its passwords kept only on this Mac and this Mac's copies of its sync key (never iCloud Keychain's;
  /// `AccountDataRemoval`, off the main thread); the list loses the row once that's done.
  /// `named`: what the error calls it (the address, or this Mac's data).
  private func remove(folder name: String, named: String) {
    dismissQuestion()
    guard removingFolder == nil, let data = app.accountData else { return }
    do {
      try data.folders.removeAccount(folderNamed: name, openFolder: data.folderName)
    } catch {
      AppDelegate.switchLog.error("account data not removed: \(String(describing: error), privacy: .public)")
      removeError = "Couldn't remove \(named). Try again."
      rebuild()
      return
    }
    removeError = nil
    removingFolder = name
    rebuild()
    let keys = syncKeyStore
    Task { [weak self] in
      await AccountDataRemoval.finish(data.folders, keys: keys)
      guard let self else { return }
      self.removingFolder = nil
      self.loadStoredAccounts()
      if self.storedAccounts.isEmpty { self.showsOtherWays = false }
      self.rebuild()
    }
  }

  /// Setup's Sync (or Later, which passes it) asked for an account (`AppServices.setupAsksSignIn`): what needs it, in one line.
  private var setupAsk: String? {
    guard app.services.setupAsksSignIn, let setup = app.onboarding else { return nil }
    let what = setup.aiOn && setup.syncOn ? "AI and Sync need" : setup.aiOn ? "AI needs" : "Sync needs"
    return "\(what) a Dew account, or pick Not now to turn \(setup.aiOn && setup.syncOn ? "them" : "it") off."
  }

  private func step(_ title: String, _ text: String) -> [SignInColumn.Row] {
    let body = NSMutableAttributedString()
    // "**email**" in the text: bold.
    let parts = text.components(separatedBy: "**")
    for (k, part) in parts.enumerated() {
      body.append(NSAttributedString(string: part, attributes: [.font: DewType.font(14, weight: k % 2 == 1 ? .bold : .regular),
                                                                .foregroundColor: NSColor.secondaryLabelColor]))
    }
    // text-size: a hero title (display at 30, as the setup's), fixed at every size.
    return [.init(TextRow(attributed: NSAttributedString(string: title, attributes: [.font: DewFont.display(30, weight: .bold),
                                                                                       .foregroundColor: NSColor.labelColor])), 0),
            .init(TextRow(attributed: body), 10)]
  }

  private func waiting(_ account: DewAccount, email address: String) -> NSView {
    var rows = step("Check your email", "We sent a 6-digit code to **\(address)**. Type it here, or open the email's link in Dew. If it isn't in your inbox, look in spam.")
    let complete = code.value.filter(\.isNumber).count == 6
    rows.append(.init(SignInFieldRow(field: code, buttonID: "signin.codeSubmit", disabled: !complete) { [weak self] in self?.submitCode(account) }, 20))
    if account.isSubmittingCode {
      rows.append(.init(SignInLoadingRow("Signing in"), 8))
    } else if let error = account.codeError {
      rows.append(.init(SignInModalLabel(error, font: DewType.font(12.5), color: .alert).with { ViewAnchors.tag($0, "signin.error") }, 8))
    } else if account.codeResent {
      rows.append(.init(TextRow("We sent a new code.", size: 12.5, color: .secondaryLabelColor)
        .with { ViewAnchors.tag($0, "signin.codeResent") }, 8))
    }
    let mail = SignInButton(kind: .secondary, title: "Open Mail", symbol: "envelope.fill") {
      guard let mailApp = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:")!) else { return }
      NSWorkspace.shared.openApplication(at: mailApp, configuration: NSWorkspace.OpenConfiguration())
    }
    mail.tagE2E("signin.openMail")
    rows.append(.init(mail, 12))
    let resend = SignInLink(title: "Send a new code") { [weak self] in
      self?.code.value = ""
      Task { await account.resendCode() }
    }
    resend.tagE2E("signin.resend")
    let back = SignInLink(title: "Use a different email") { [weak self] in
      self?.code.value = ""
      account.resetSignIn()
    }
    back.tagE2E("signin.back")
    for link in [resend, back] {
      link.alphaValue = account.isSubmittingCode ? 0.5 : 1
      link.isEnabled = !account.isSubmittingCode
    }
    rows.append(.init(SignInLinks(links: [resend, back]), 16))
    DispatchQueue.main.async { [weak self] in self?.focus(self?.code) }
    return SignInColumn(rows: rows)
  }

  private func confirmLink(_ account: DewAccount, email address: String) -> NSView {
    var rows = step("Sign in to Dew?", "A sign-in link for **\(address)** was opened. Only continue if you asked for this link.")
    if app.accountData?.signInOpensOtherData(email: address) == true, let line = AlertCatalog.downloadsStop(app.activeDownloadCount) {
      rows.append(.init(TextRow(line, size: 14, color: .secondaryLabelColor).with { ViewAnchors.tag($0, "signin.downloadsStop") }, 8))
    }
    let confirm = SignInButton(kind: .primary, title: "Sign in as \(address)") { [weak self] in
      guard let self, self.confirmEnabled else { return }
      Task { if await account.confirmPendingLink() { self.finishSignIn() } }
    }
    confirm.tagE2E("signin.confirmLink")
    // Only after a moment.
    confirmEnabled = false
    confirm.isEnabledButton = false
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak confirm] in
      self?.confirmEnabled = true
      confirm?.isEnabledButton = true
    }
    rows.append(.init(confirm, 20))
    let cancel = SignInButton(kind: .secondary, title: "Cancel") { account.resetSignIn() }
    cancel.tagE2E("signin.cancelLink")
    rows.append(.init(cancel, 9))
    return SignInColumn(rows: rows)
  }

  private func askForName(_ account: DewAccount) -> NSView {
    var rows = step("What should we call you?", "You're in. This name goes on your Dew account.")
    let hasName = !name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    rows.append(.init(SignInFieldRow(field: name, buttonID: "signin.nameSubmit", disabled: !hasName || account.isSavingName) { [weak self] in
      self?.submitName(account)
    }, 20))
    if account.isSavingName {
      rows.append(.init(SignInLoadingRow("Saving"), 8))
    } else if let error = account.nameError {
      rows.append(.init(SignInModalLabel(error, font: DewType.font(12.5), color: .alert).with { ViewAnchors.tag($0, "signin.error") }, 8))
    }
    let skip = SignInLink(title: "Skip") { [weak self] in
      account.skipName()
      self?.finishSignIn()
    }
    skip.tagE2E("signin.skipName")
    rows.append(.init(skip, 16))
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.focus(self?.name) }
    return SignInColumn(rows: rows)
  }

  private func focus(_ field: SignInField?) {
    guard let field, let window = field.window else { return }
    if window.firstResponder !== field.field.currentEditor() { window.makeFirstResponder(field.field) }
  }

  // MARK: Typing

  func controlTextDidChange(_ obj: Notification) {
    guard let field = obj.object as? NSTextField else { return }
    // Only the arrow's graying follows the typing: the column isn't made again, which took the keyboard from the field
    // at each key (account/welcome "Name on screen": the code never reached six digits).
    if field === code.field {
      let digits = String(code.value.filter(\.isNumber).prefix(6))
      if digits != code.value { code.value = digits }
      (code.superview as? SignInFieldRow)?.disabled = digits.count != 6
      if digits.count == 6, let account { submitCode(account) }
    } else if field === name.field, let account {
      let hasName = !name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      (name.superview as? SignInFieldRow)?.disabled = !hasName || account.isSavingName
    }
  }

  /// The step's cancel button, pressed (Esc): false when the step has none, or it's grayed (the code being checked).
  private func cancelStep() -> Bool {
    guard intro.isComplete, let account else { return false }
    // "Use another account": Esc goes back to the list (not while a sign-in is under way: its Cancel is there).
    if showsOtherWays, listAvailable, !working, columnKey.hasPrefix("welcome") {
      backToList()
      return true
    }
    switch account.signInStep {
    case .waitingForCode:
      guard !account.isSubmittingCode else { return false }
      code.value = ""
      account.resetSignIn()
    case .confirmLink: account.resetSignIn()
    case .askForName:
      account.skipName()
      finishSignIn()
    default: return false
    }
    return true
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if selector == #selector(NSResponder.insertNewline(_:)), let account {
      if control === email.field { continueWithEmail(account) } else if control === code.field { submitCode(account) } else if control === name.field { submitName(account) }
      return true
    }
    if selector == #selector(NSResponder.cancelOperation(_:)), let account {
      switch account.signInStep {
      case .waitingForCode:
        code.value = ""
        account.resetSignIn()
      case .confirmLink: account.resetSignIn()
      case .askForName:
        account.skipName()
        finishSignIn()
      default: return false
      }
      return true
    }
    return false
  }

  // MARK: Actions (`SignInModalView`'s)

  private func continueWithEmail(_ account: DewAccount) {
    let trimmed = email.value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard account.signInStep != .working, !providers.isWorking else { return }
    guard !trimmed.isEmpty else { return focus(email) }
    Task { await account.signIn(email: trimmed.lowercased()) }
  }

  private func submitName(_ account: DewAccount) {
    let trimmed = name.value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    Task {
      await account.continueSignIn(name: trimmed)
      if account.signInStep == .idle { finishSignIn() }
    }
  }

  private func submitCode(_ account: DewAccount) {
    guard code.value.filter(\.isNumber).count == 6, !account.isSubmittingCode else { return }
    let typed = code.value
    Task {
      await account.submitCode(typed)
      if account.codeError != nil { code.value = "" }
      finishIfSignedIn(account)
    }
  }

  private func finishIfSignedIn(_ account: DewAccount) {
    if account.isSignedIn, account.signInStep != .askForName, account.signInStep != .working { finishSignIn() }
  }

  private func signInWithApple(_ account: DewAccount) {
    guard let backend else { return }
    providers.apple(config: backend.config, over: window, embedded: true) { [weak self] result in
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

  private func signInWithGoogle(_ account: DewAccount) {
    guard let backend else { return }
    Task { [weak self] in
      guard let self else { return }
      do {
        // Through Dew's server (it holds Dew's own Google web client and its secret, SignInModalView's).
        let grant = try await self.providers.google(config: backend.config, over: self.window)
        await account.signInWithGoogle(grant)
        self.finishIfSignedIn(account)
      } catch {
        account.reportSignInFailure(error)
      }
    }
  }

  /// Signed in: a toast says so, unless setup follows in the card (`SignInModal.postsSignedInToast`).
  private func finishSignIn() {
    guard let backend else { return }
    if SignInModal.postsSignedInToast(account: backend.account, app: app) {
      backend.toast?("Signed in to Dew", backend.account.profile?.email, "person.crop.circle.badge.checkmark", false)
    }
    if app.commandSystem?.env.modals.modal == .signIn { app.commandSystem?.env.modals.dismiss() }
  }

  // MARK: A dropped link

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

  // Pointer action: sign-in-drop
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let backend, let account else { return false }
    let board = sender.draggingPasteboard
    let text = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.absoluteString ?? board.string(forType: .string)
    guard let text, let link = DewMagicLink.parse(text: text, apiBase: backend.config.apiBase) else { return false }
    Task { [weak self] in
      guard await account.completeMagicLink(link), account.signInStep != .askForName else { return }
      self?.finishSignIn()
    }
    return true
  }

  // MARK: Layout

  override func layout() {
    super.layout()
    glass.cornerRadius = cornerRadius
    glass.frame = bounds
    layer?.cornerRadius = cornerRadius
    welcomeButton.frame = SignInWelcomeButton.frame(in: bounds)
    welcomeReady.frame = bounds
    let columnX: CGFloat = 34
    let ls = logo.fittingSize
    logo.frame = CGRect(x: columnX, y: 30 + 37, width: ls.width, height: ls.height)
    let fs = footer.fittingSize
    footer.frame = CGRect(x: columnX, y: bounds.height - 30 - fs.height, width: Self.columnWidth, height: fs.height)
    // The middle, centered between the logo and the footer (the Spacers either side).
    if let column = column as? SignInColumn {
      let h = column.height(width: Self.columnWidth)
      let top = logo.frame.maxY, bottom = footer.frame.minY
      column.frame = CGRect(x: columnX, y: top + max(0, (bottom - top - h) / 2), width: Self.columnWidth, height: h)
    }
    let slotX = columnX + Self.columnWidth + 34 + 20
    let slot = CGRect(x: slotX, y: 20, width: max(0, bounds.width - slotX - 20), height: max(0, bounds.height - 40))
    // The app picture's window keeps its shape, fitted and centered in the slot (it does that itself).
    preview.frame = slot
    if let webView = shownAppleWebView {
      if applePage?.webView !== webView {
        applePage?.removeFromSuperview()
        let page = ApplePage(webView: webView)
        addSubview(page, positioned: .above, relativeTo: preview)
        applePage = page
      }
      applePage?.frame = slot
    } else if let page = applePage {
      page.removeFromSuperview()
      applePage = nil
    }
    preview.isHidden = applePage != nil
    question?.frame = bounds
    applyIntro()
  }
}

/// The column's rows, each `spacing` under the one before; an overlay row sits under the last row without taking room
/// (the status under the email: nothing above moves).
@MainActor
final class SignInColumn: NSView {
  struct Row {
    let view: NSView
    let spacing: CGFloat
    var overlay = false
    init(_ view: NSView, _ spacing: CGFloat, overlay: Bool = false) {
      self.view = view
      self.spacing = spacing
      self.overlay = overlay
    }
  }

  private let rows: [Row]

  init(rows: [Row]) {
    self.rows = rows
    super.init(frame: .zero)
    for r in rows { addSubview(r.view) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private func rowHeight(_ view: NSView, width: CGFloat) -> CGFloat {
    if let r = view as? ListRow { return r.height(width: width) }
    return view.fittingSize.height
  }

  func height(width: CGFloat) -> CGFloat {
    var h: CGFloat = 0
    for (k, r) in rows.enumerated() where !r.overlay { h += (k > 0 ? r.spacing : 0) + rowHeight(r.view, width: width) }
    return h
  }

  /// An overlay row lies under the column's own height, out of its bounds: it takes its clicks all the same (Skip for
  /// now, the status's Cancel).
  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    for r in rows where r.overlay && !r.view.isHidden && r.view.frame.contains(local) {
      if let hit = r.view.hitTest(local) { return hit }
    }
    return super.hitTest(point)
  }

  override func layout() {
    super.layout()
    var y: CGFloat = 0
    var overlayY: CGFloat = 0
    for (k, r) in rows.enumerated() {
      let h = rowHeight(r.view, width: bounds.width)
      let fits = r.view is SignInLinks || r.view is SignInLink || r.view is SignInWelcomeTitle
      let w = fits ? min(bounds.width, r.view.fittingSize.width) : bounds.width
      if r.overlay {
        overlayY += r.spacing
        r.view.frame = CGRect(x: 0, y: y + overlayY, width: w, height: h)
        overlayY += h
      } else {
        y += k > 0 ? r.spacing : 0
        r.view.frame = CGRect(x: 0, y: y, width: w, height: h)
        y += h
      }
    }
  }
}

/// Text as one shape layer per letter (the sign-in intro's typing and ink, `SignInIntroInk`): each letter's glyphs as a
/// path, so a frame of the intro sets only a letter's fill and opacity, never draws text or lays out. In a flipped
/// layer, the line's baseline at `baseline`, its first letter at x 0.
@MainActor
final class IntroLetters {
  let layer = StillLayer()
  private(set) var letters: [StillShapeLayer] = []
  /// The line's advance width.
  private(set) var width: CGFloat = 0
  private var built: (text: String, font: NSFont)?

  /// Builds the letters of `text` in `font` (again only when either changed), its baseline at `baseline`.
  func set(_ text: String, font: NSFont, baseline: CGFloat) {
    if built?.text != text || built?.font != font {
      built = (text, font)
      for l in letters { l.removeFromSuperlayer() }
      letters = []
      let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
      width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      var paths = [CGMutablePath](repeating: CGMutablePath(), count: (text as NSString).length)
      for k in paths.indices { paths[k] = CGMutablePath() }
      for run in (CTLineGetGlyphRuns(line) as? [CTRun]) ?? [] {
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        var indices = [CFIndex](repeating: 0, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
        CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
        let attributes = CTRunGetAttributes(run) as NSDictionary
        // The run's own font (a fallback's, for a letter the display font lacks).
        let runFont: CTFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? (font as CTFont)
        for k in 0..<count {
          // The font's y-up glyph, flipped onto the baseline.
          var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: positions[k].x, ty: 0)
          if let path = CTFontCreatePathForGlyph(runFont, glyphs[k], &t), indices[k] < paths.count {
            paths[indices[k]].addPath(path)
          }
        }
      }
      // One layer per letter (a character's UTF-16 index; nothing for the ones with no glyph of their own).
      var index = 0
      for ch in text {
        let length = (String(ch) as NSString).length
        let path = CGMutablePath()
        for k in index..<min(paths.count, index + length) { path.addPath(paths[k]) }
        let shape = StillShapeLayer()
        shape.path = path
        layer.addSublayer(shape)
        letters.append(shape)
        index += length
      }
    }
    for l in letters { l.position = CGPoint(x: 0, y: baseline); l.bounds = .zero; l.anchorPoint = .zero }
  }

  /// Letter `i` in `color` at `opacity` (set only when it changed).
  func paint(_ i: Int, _ color: CGColor, opacity: Float) {
    guard i < letters.count else { return }
    let l = letters[i]
    if l.fillColor.map({ !CFEqual($0, color) }) ?? true { l.fillColor = color }
    if l.opacity != opacity { l.opacity = opacity }
  }
}

/// The logo (`SignInLogo`): Dew's tile (42 pt, r22.5 %, a 0.5 pt edge and a soft shadow) and "Dew" (display 25 semibold)
/// 9 pt after it, its capitals centered on the tile. In the sign-in intro (`showIntro`) the mark is in place from the
/// start (brought in by the ring, `nameByRing`) or spins and springs in, and "Dew" types in beside it a letter at a time
/// (`dewLetterOpacity`) in the intro's ink, white on the ripple's glass turning to the text color (`ink(glyph:)`, glyphs
/// 1–3).
@MainActor
final class SignInLogo: NSView {
  private let mark = StillLayer()
  private let tile = StillLayer()
  private let edge = StillShapeLayer()
  /// The name's metrics (hidden; the letters draw it).
  private let label = Label(labelWithString: "Dew")
  private let name = IntroLetters()
  private var reveal = SignInCardReveal.shown
  private var nameMask: StillGradientLayer?
  /// The app icon picked and whether the Mac is dark, as last read (`AppIconController` is `@Observable`: the logo
  /// follows the App icon pick, and layout reads only these).
  private struct Icon: Equatable {
    var choice: String
    var macDark: Bool
  }
  private var icon = Icon(choice: "dew", macDark: false)
  private var iconObservation: StateObservation?
  /// What the tile's picture was last drawn for (`showTile`).
  private var tileDrawn: TileDrawn?
  private struct TileDrawn: Equatable {
    var icon: Icon
    var points: CGFloat
    var scale: CGFloat
  }

  private static func readIcon() -> Icon {
    Icon(choice: AppIconController.shared.choice.rawValue, macDark: AppIconController.shared.macDark)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    iconObservation?.cancel()
    iconObservation = nil
    guard window != nil else { return }
    icon = Self.readIcon()
    needsLayout = true
    iconObservation = StateObservation(value: { Self.readIcon() }, changed: { [weak self] _ in
      self?.icon = Self.readIcon()
      self?.needsLayout = true
    })
  }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    tile.contentsGravity = .resizeAspect
    // Mipmapped for the glide, which shrinks the picture drawn for the glass (`showTile`) to the tile's place.
    tile.minificationFilter = .trilinear
    mark.addSublayer(tile)
    edge.fillColor = nil
    edge.lineWidth = 0.5
    mark.addSublayer(edge)
    layer?.addSublayer(mark)
    label.font = DewFont.display(25, weight: .semibold)  // text-size: the Dew lockup beside its 42 pt tile (a logo)
    label.isHidden = true
    addSubview(label)
    layer?.addSublayer(name.layer)
    setAccessibilityElement(true)
    setAccessibilityLabel("Dew")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    NSSize(width: 42 + 9 + label.intrinsicContentSize.width - 4, height: 42)
  }

  /// The intro's moment (from the card's `SignInIntroScope`): only layer properties change.
  func showIntro(_ reveal: SignInCardReveal) {
    guard reveal != self.reveal else { return }
    self.reveal = reveal
    applyIntro()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  /// The tile's picture, drawn at its pixels (`DewMarkImage.tile`) for the size it shows at: 42 pt at rest, and while
  /// the intro plays as large as the glass shows the name (`nameScale`), the glide shrinking it from there. The 512 px
  /// picture handed to the layer whole came out jagged, shrunk by the layer's own filter.
  private func showTile() {
    let large = reveal.isComplete ? 1 : max(1, CGFloat(IntroTiming.current.nameScale))
    let drawn = TileDrawn(icon: icon, points: 42 * large, scale: window?.backingScaleFactor ?? 2)
    guard drawn != tileDrawn else { return }
    tileDrawn = drawn
    tile.contents = DewMarkImage.tile(points: drawn.points, icon: icon.choice, dark: icon.macDark, scale: drawn.scale)
  }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    mark.bounds = CGRect(x: 0, y: 0, width: 42, height: 42)
    mark.position = CGPoint(x: 21, y: 21)
    tile.frame = mark.bounds
    tile.shadowOpacity = 1
    tile.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.3 : 0.12).cgColor
    tile.shadowRadius = 42 / 24 + 0.6
    tile.shadowOffset = CGSize(width: 0, height: -(42 / 40 + 0.3))
    edge.frame = mark.bounds
    edge.path = Shapes.continuous(CGRect(x: 0.25, y: 0.25, width: 41.5, height: 41.5), radius: 42 * 0.225)
    edge.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.07)).cgColor
    let font = label.font ?? DewFont.display(25, weight: .semibold)  // text-size: the Dew lockup (a logo)
    // The baseline where the capitals' middle meets the tile's.
    let baseline = 21 + font.capHeight / 2
    name.set("Dew", font: font, baseline: 0)
    name.layer.bounds = CGRect(x: 0, y: -font.ascender, width: name.width, height: font.ascender - font.descender)
    name.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
    name.layer.position = CGPoint(x: 42 + 9 + name.width / 2, y: baseline + (-font.ascender + (font.ascender - font.descender) / 2))
    CATransaction.commit()
    applyIntro()
  }

  private func applyIntro() {
    let dark = ColorMath.isDark(effectiveAppearance)
    let text = NSColor.labelColor.cgColor(in: effectiveAppearance)
    let timing = IntroTiming.current
    let t = reveal.frame.writeTime
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    showTile()
    for i in 0..<3 {
      let ink = reveal.isComplete ? nil : SignInReveal.ink(glyph: 1 + i, frame: reveal.frame, dark: dark)
      let opacity = reveal.isComplete ? 1 : timing.dewLetterOpacity(at: t, index: i)
      name.paint(i, ink?.cgColor ?? text, opacity: Float(opacity))
    }
    // Brought in by the ring wiping the dew instead (`nameByRing`): in place from the start.
    if reveal.isComplete || timing.nameByRing > 0 {
      mark.transform = CATransform3DIdentity
      mark.opacity = 1
      name.layer.transform = CATransform3DIdentity
      name.layer.opacity = 1
      name.layer.filters = nil
      name.layer.mask = nil
    } else {
      let m = timing.mark(at: t)
      mark.transform = CATransform3DRotate(CATransform3DMakeScale(CGFloat(m.scale), CGFloat(m.scale), 1), CGFloat(m.rotation) * .pi / 180, 0, 0, 1)
      mark.opacity = Float(m.opacity)
      let word = timing.word(at: t)
      name.layer.transform = CATransform3DMakeTranslation(CGFloat(word.dx), 0, 0)
      name.layer.opacity = Float(word.opacity)
      if word.blur > 0.01 {
        if !layerUsesCoreImageFilters { layerUsesCoreImageFilters = true }
        name.layer.filters = PreviewInk.blur(CGFloat(word.blur)).map { [$0] }
      } else {
        name.layer.filters = nil
      }
      if let edges = word.mask {
        // Wiped in: a soft edge sweeping across it, left to right.
        let mask = nameMask ?? StillGradientLayer()
        nameMask = mask
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.colors = [NSColor.black.cgColor, NSColor.clear.cgColor]
        mask.locations = [NSNumber(value: edges.0), NSNumber(value: edges.1)]
        mask.frame = name.layer.bounds
        name.layer.mask = mask
      } else {
        name.layer.mask = nil
      }
    }
    CATransaction.commit()
  }
}

/// "welcome home" on two lines (display 50 bold, at the font's own line height) with the brand's three-stroke spark at
/// its top right (fig, raspberry, mandarin capsules). In the sign-in intro (`showIntro`, `SignInWelcomeTitle`) it types
/// itself in a letter at a time (`letterOpacity`) in the intro's ink (`ink(glyph:)`, glyphs 8–18), laid out as at rest
/// from the first letter; on the glass it's one row, "home" beside "welcome", centered where the two lines are, and
/// drops to its own line as the words glide into place (`homeSlide`); then the strokes pop in one after another
/// (`stroke(at:)`). Each letter is its own shape layer: a frame sets fills, opacities and transforms only.
@MainActor
final class SignInWelcomeTitle: NSView, ListRow {
  /// The two lines' metrics (hidden; the letters draw them).
  private let label = Label(labelWithString: "")
  private let lines = [IntroLetters(), IntroLetters()]
  private var strokes: [CAShapeLayer] = []
  /// Each stroke's place and turn at rest, about the spark's middle.
  private var strokeRest: [(position: CGPoint, angle: CGFloat)] = []
  private var sparkCenter = CGPoint.zero
  private let size: CGFloat = 50
  private var reveal = SignInCardReveal.shown
  private var lineHeight: CGFloat = 0
  /// The two lines: "welcome home" (the intro's), or "welcome back" over the accounts on this Mac.
  private let words: [String]

  init(words: [String] = ["welcome", "home"]) {
    self.words = words
    super.init(frame: .zero)
    wantsLayer = true
    let font = DewFont.display(size, weight: .bold)  // text-size: welcome's hero (50), fixed
    // The lines keep the font's own height, with no extra spacing.
    label.attributedStringValue = NSAttributedString(string: words.joined(separator: "\n"), attributes: [.font: font, .foregroundColor: NSColor.labelColor])
    label.maximumNumberOfLines = 2
    label.isHidden = true
    addSubview(label)
    for line in lines { layer?.addSublayer(line.layer) }
    // The catalog's fig, raspberry and mandarin, their light values in both appearances.
    for color in [BrandColor.fig.nsColor(dark: false), BrandColor.raspberry.nsColor(dark: false), BrandColor.mandarin.nsColor(dark: false)] {
      let s = StillShapeLayer()
      // Display P3: blended unclamped (`NSColor.composable`).
      s.fillColor = NSColor.composable(color.cgColor)
      layer?.addSublayer(s)
      strokes.append(s)
    }
    setAccessibilityElement(true)
    setAccessibilityLabel(words.joined(separator: " "))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    return NSSize(width: s.width - 4, height: s.height)
  }

  func height(width: CGFloat) -> CGFloat { label.intrinsicContentSize.height }

  /// The intro's moment (from the card's `SignInIntroScope`): only layer properties change.
  func showIntro(_ reveal: SignInCardReveal) {
    guard reveal != self.reveal else { return }
    self.reveal = reveal
    applyIntro()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let font = DewFont.display(size, weight: .bold)  // text-size: welcome's hero (50), fixed
    lineHeight = NSLayoutManager().defaultLineHeight(for: font)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (k, word) in words.enumerated() {
      lines[k].set(word, font: font, baseline: font.ascender)
      lines[k].layer.anchorPoint = .zero
      lines[k].layer.bounds = CGRect(x: 0, y: 0, width: lines[k].width, height: lineHeight)
      lines[k].layer.position = CGPoint(x: 0, y: CGFloat(k) * lineHeight)
    }
    // The spark (`SignInSpark`, `.overlay(alignment: .topTrailing)`): its box (the widest capsule's, 0.06 × 0.22 size)
    // at the title's top right, moved (0.22, −0.08) × size; each capsule 0.06 × size wide, turned and moved from the
    // box's middle.
    sparkCenter = CGPoint(x: bounds.width - size * 0.03 + size * 0.22, y: size * 0.11 - size * 0.08)
    let specs: [(h: CGFloat, angle: CGFloat, dx: CGFloat, dy: CGFloat)] = [(0.22, 10, -0.06, -0.04), (0.2, 55, 0.06, 0.04), (0.16, 95, 0.1, 0.2)]
    strokeRest = []
    for (k, spec) in specs.enumerated() {
      let w = size * 0.06, h = size * spec.h
      let path = CGMutablePath()
      path.addRoundedRect(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h), cornerWidth: w / 2, cornerHeight: w / 2)
      strokes[k].path = path
      strokeRest.append((CGPoint(x: size * spec.dx, y: size * spec.dy), spec.angle * .pi / 180))
    }
    CATransaction.commit()
    applyIntro()
  }

  private func applyIntro() {
    guard strokeRest.count == strokes.count, lines[0].letters.count == words[0].count else { return }
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let text = NSColor.labelColor.cgColor(in: appearance)
    let timing = IntroTiming.current
    let complete = reveal.isComplete
    let t = reveal.frame.writeTime
    // 1 on the glass (one row), 0 in place (two lines).
    let row = complete ? 0 : 1 - timing.glide(at: reveal.frame.signTime)
    // text-size: welcome's hero (50), fixed
    let space = (" " as NSString).size(withAttributes: [.font: DewFont.display(size, weight: .bold)]).width
    let slide = SignInReveal.homeSlide(row)
    // The row stays centered as it closes up, on the glide's own clock, so "welcome" only ever moves one way.
    let shift = -(space + lines[1].width) / 2 * CGFloat(row)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    lines[0].layer.transform = row > 0 ? CATransform3DMakeTranslation(shift, 0, 0) : CATransform3DIdentity
    lines[1].layer.transform = row > 0
      ? CATransform3DMakeTranslation(shift + (lines[0].width + space) * CGFloat(slide.across), -lineHeight * CGFloat(slide.down), 0)
      : CATransform3DIdentity
    var index = 0
    for (k, line) in lines.enumerated() {
      for i in line.letters.indices {
        let ink = complete ? nil : SignInReveal.ink(glyph: 8 + index, frame: reveal.frame, dark: dark)
        let opacity = complete ? 1 : timing.letterOpacity(at: t, index: index, line: k)
        line.paint(i, ink?.cgColor ?? text, opacity: Float(opacity))
        index += 1
      }
    }
    // The spark follows the row's end (`offset(x: oneRowExtra / 2 * row)`); each stroke pops about the spark's middle.
    let center = CGPoint(x: sparkCenter.x + SignInReveal.oneRowExtra(size) / 2 * CGFloat(row), y: sparkCenter.y)
    for (k, stroke) in strokes.enumerated() {
      let pop = complete ? (scale: 1.0, opacity: 1.0) : timing.stroke(at: t, index: k)
      let s = CGFloat(pop.scale), rest = strokeRest[k]
      stroke.position = CGPoint(x: center.x + rest.position.x * s, y: center.y + rest.position.y * s)
      stroke.setAffineTransform(CGAffineTransform(rotationAngle: rest.angle).scaledBy(x: s, y: s))
      stroke.opacity = Float(pop.opacity)
    }
    CATransaction.commit()
  }
}

/// A card button (`SignInCardButtonStyle`): 14 pt medium, 12 × 10 pt in, r9, full width; Google and secondary white at
/// 75 % (10 % dark) with a 10 % edge, Apple black (white dark), primary the mandarin; pressed 82 % and 98.5 %; 50 %
/// while it can't be pressed.
@MainActor
final class SignInButton: NSView, ListRow {
  /// Enabled to VoiceOver as it's enabled to a click: a button that can't be pressed reads disabled.
  override func isAccessibilityEnabled() -> Bool { isEnabledButton }
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  enum Kind { case google, apple, primary, secondary }

  private let kind: Kind
  private let label = Label(labelWithString: "")
  private let icon = StillLayer()
  private let image: NSImage?
  private let symbol: String?
  private let action: () -> Void
  private let edge = StillShapeLayer()
  var isEnabledButton = true { didSet { needsLayout = true; if isEnabledButton != oldValue { Pointer.refresh(self) } } }
  private var pressed = false
  /// How far the sign-in intro has brought it in (`signInReveal(.button(…))`), composed with its own press and fade.
  var introReveal = IntroRevealState.shown {
    didSet { if introReveal != oldValue { applyMotion() } }
  }

  init(kind: Kind, title: String, image: NSImage? = nil, symbol: String? = nil, action: @escaping () -> Void) {
    self.kind = kind
    self.image = image
    self.symbol = symbol
    self.action = action
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
    icon.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer?.addSublayer(icon)
    DewType.track(label, 14, weight: .medium)
    label.stringValue = title
    label.lineBreakMode = .byTruncatingMiddle
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(title)
    Pointer.button(self) { [weak self] in self?.isEnabledButton ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func tagE2E(_ id: String) {
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
  }

  func height(width: CGFloat) -> CGFloat { ceil(label.intrinsicContentSize.height) + 20 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    let fill: NSColor
    let ink: NSColor
    switch kind {
    case .apple:
      fill = dark ? .white : .black
      ink = dark ? .black : .white
    case .primary:
      fill = SignInCard.accent
      ink = SignInCard.onAccent
    default:
      fill = NSColor.white.withAlphaComponent(dark ? 0.1 : 0.75)
      ink = .labelColor
    }
    layer?.backgroundColor = fill.cgColor(in: appearance)
    edge.isHidden = kind == .apple || kind == .primary
    edge.frame = bounds
    edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 8.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.1).cgColor(in: appearance)
    label.textColor = ink
    let ls = label.intrinsicContentSize
    var glyphWidth: CGFloat = 0
    if let image {
      icon.contents = image
      glyphWidth = 14
      icon.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
    } else if let symbol, let g = SymbolImages.image(symbol, pointSize: kind == .secondary ? 13 : 14, color: ink, appearance: appearance,
                                                     scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: icon)
      glyphWidth = g.size.width
      icon.bounds = CGRect(origin: .zero, size: g.size)
    }
    let total = (glyphWidth > 0 ? glyphWidth + 8 : 0) + min(ls.width - 4, bounds.width - 24)
    var x = (bounds.width - total) / 2
    if glyphWidth > 0 {
      icon.position = CGPoint(x: x + glyphWidth / 2, y: bounds.midY)
      x += glyphWidth + 8
    }
    label.frame = CGRect(x: x - 2, y: (bounds.height - ls.height) / 2, width: min(ls.width, bounds.width - 24 + 4), height: ls.height)
    applyMotion()
  }

  /// Its fade (disabled 50 %, pressed 82 %) and press (98.5 %) inside the intro's reveal (faded, scaled about its
  /// middle, moved, blurred: `signInReveal`).
  private func applyMotion() {
    alphaValue = (isEnabledButton ? (pressed ? 0.82 : 1) : 0.5) * CGFloat(introReveal.opacity)
    guard let layer else { return }
    let s: CGFloat = pressed ? 0.985 : 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.transform = SignInReveal.transform(scale: s * CGFloat(introReveal.scale), dx: CGFloat(introReveal.dx), dy: CGFloat(introReveal.dy), of: layer)
    CATransaction.commit()
    if introReveal.blur > 0.01 {
      if !layerUsesCoreImageFilters { layerUsesCoreImageFilters = true }
      contentFilters = PreviewInk.blur(CGFloat(introReveal.blur)).map { [$0] } ?? []
    } else if !contentFilters.isEmpty {
      contentFilters = []
    }
  }

  private func press(_ on: Bool) {
    pressed = on
    applyMotion()
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) { if isEnabledButton { press(true) } }
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return }
    press(false)
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
}

/// A field (`SignInFieldRow`'s): plain, 14 pt, 12 × 10 pt in, on primary at 5 % (8 % dark) with an 8 % edge, r9.
@MainActor
final class SignInField: NSView {
  /// A tap area takes no click into a window that isn't key or with Dew behind (the window-activating click only brings
  /// the window forward); a background test run's posted press is no such click (`ActivatingPress`).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !ActivatingPress.isActivating(in: window) }
  let field = NSTextField()
  private let edge = StillShapeLayer()
  var isEnabled = true { didSet { field.isEnabled = isEnabled } }

  var value: String {
    get { field.stringValue }
    set { field.stringValue = newValue }
  }

  /// `contentType`: what macOS's AutoFill may offer (the email's addresses, the code from Mail or Messages); none gets
  /// nothing (`NativeFieldAutoFill`).
  /// The email and name fields' size; "Skip for now" / "Not now" match it.
  static let fontSize: CGFloat = 14

  init(placeholder: String, size: CGFloat = SignInField.fontSize, weight: NSFont.Weight = .regular, design: DewType.Design = .default,
       contentType: NSTextContentType? = nil) {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    edge.fillColor = nil
    edge.lineWidth = 1
    layer?.addSublayer(edge)
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    DewType.track(field, size, weight: weight, design: design)
    field.placeholderString = placeholder
    field.contentType = contentType
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    addSubview(field)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  var height: CGFloat { ceil(field.intrinsicContentSize.height) + 20 }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let dark = ColorMath.isDark(appearance)
    layer?.backgroundColor = NSColor.labelColor.opacity(dark ? 0.08 : 0.05).cgColor(in: appearance)
    edge.frame = bounds
    edge.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 8.5)
    edge.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: appearance)
    let fh = field.intrinsicContentSize.height
    field.frame = CGRect(x: 12 - 2, y: (bounds.height - fh) / 2, width: bounds.width - 24 + 4, height: fh)
  }

  // Pointer action: none — a click focuses the field
  override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(field) }
}

/// A field with its arrow (`SignInFieldRow`): the field, 8 pt, the mandarin arrow (40 × 38, r9; 50 % while it can't go).
@MainActor
final class SignInFieldRow: NSView, ListRow {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let fieldView: SignInField
  private let arrow = StillLayer()
  private let glyph = StillLayer()
  /// Grayed (50 %), with no pointing hand, and a click does nothing.
  var disabled: Bool {
    didSet {
      guard disabled != oldValue else { return }
      needsLayout = true
      Pointer.refresh(arrowBox)
    }
  }
  private let submit: () -> Void
  /// The arrow takes the first click into a window that isn't key, as the row does (`StandardButton`'s note); the
  /// field's well doesn't: the click that makes the window key doesn't focus it (the first-click spec's tap areas).
  private let arrowBox: NSView = FirstMouseFromSuperview()
  private var pressed = false

  init(field: SignInField, buttonID: String, disabled: Bool, submit: @escaping () -> Void) {
    fieldView = field
    self.disabled = disabled
    self.submit = submit
    super.init(frame: .zero)
    addSubview(field)
    arrowBox.wantsLayer = true
    arrowBox.layer?.cornerRadius = 9
    arrowBox.layer?.cornerCurve = .continuous
    glyph.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    arrowBox.layer?.addSublayer(glyph)
    arrowBox.setAccessibilityRole(.button)
    arrowBox.setAccessibilityElement(true)
    arrowBox.setAccessibilityLabel("Continue")
    arrowBox.setAccessibilityIdentifier(buttonID)
    ViewAnchors.tag(arrowBox, buttonID)
    addSubview(arrowBox)
    Pointer.button(arrowBox) { [weak self] in self.map { !$0.disabled } ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { max(fieldView.height, 38) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    let fh = fieldView.height
    fieldView.frame = CGRect(x: 0, y: (bounds.height - fh) / 2, width: bounds.width - 8 - 40, height: fh)
    arrowBox.frame = CGRect(x: bounds.width - 40, y: (bounds.height - 38) / 2, width: 40, height: 38)
    arrowBox.layer?.backgroundColor = SignInCard.accent.cgColor(in: appearance)
    arrowBox.alphaValue = disabled ? 0.5 : (pressed ? 0.82 : 1)
    if let g = SymbolImages.image("arrow.right", pointSize: 14, weight: .semibold, color: SignInCard.onAccent, appearance: appearance,
                                 scale: window?.backingScaleFactor ?? 2) {
      g.apply(to: glyph)
      glyph.frame = CGRect(x: (40 - g.size.width) / 2, y: (38 - g.size.height) / 2, width: g.size.width, height: g.size.height)
    }
  }

  // Pointer action: none — a click focuses the field
  override func mouseDown(with event: NSEvent) {
    guard !disabled, arrowBox.frame.contains(convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
    pressed = true
    arrowBox.layer?.transform = PeekSpring.transform(scale: CGSize(width: 0.97, height: 0.97), of: arrowBox.layer!, size: arrowBox.bounds.size)
    needsLayout = true
  }

  // Pointer action: none — a click focuses the field
  override func mouseUp(with event: NSEvent) {
    guard pressed else { return }
    pressed = false
    arrowBox.layer?.transform = CATransform3DIdentity
    needsLayout = true
    if arrowBox.frame.contains(convert(event.locationInWindow, from: nil)) { submit() }
  }
}

/// "or" between the providers and the email (12 pt, gray) with a primary-at-12 % line either side, 8 pt apart.
@MainActor
final class SignInOrDivider: NSView, ListRow {
  private let label = Label(labelWithString: "or")
  private let left = StillLayer()
  private let right = StillLayer()

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.addSublayer(left)
    layer?.addSublayer(right)
    DewType.track(label, 12)
    addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat { ceil(label.intrinsicContentSize.height) }

  override func layout() {
    super.layout()
    let appearance = effectiveAppearance
    label.textColor = .secondaryLabelColor
    let ls = label.intrinsicContentSize
    label.frame = CGRect(x: (bounds.width - ls.width) / 2, y: 0, width: ls.width, height: ls.height)
    let lw = (bounds.width - (ls.width - 4) - 16) / 2
    for (k, line) in [left, right].enumerated() {
      line.frame = CGRect(x: k == 0 ? 0 : bounds.width - lw, y: bounds.height / 2, width: lw, height: 1)
      line.backgroundColor = NSColor.labelColor.opacity(0.12).cgColor(in: appearance)
    }
  }
}

/// `Label(message, systemImage: "exclamationmark.triangle.fill")` in the alert color: the card's error lines.
extension SignInModalLabel: ListRow {
  func height(width: CGFloat) -> CGFloat { size(for: width).height }
}

/// `LoadingEllipsisText` at 12.5 pt in gray (a dot more every 0.4 s, up to three: the modal's `SignInModalLoading`),
/// and a link 10 pt after the words when given, centered on each other: it moves with the dots. A new dot lays out only
/// this row.
@MainActor
final class SignInLoadingRow: NSView, ListRow {
  private let loading: SignInModalLoading
  private let cancel: SignInLink?
  private static let gap: CGFloat = 10

  init(_ text: String, cancel: SignInLink? = nil) {
    loading = SignInModalLoading(text: text, font: DewType.font(12.5))
    self.cancel = cancel
    super.init(frame: .zero)
    addSubview(loading)
    if let cancel { addSubview(cancel) }
    loading.relayoutsUpTo = { $0 is SignInLoadingRow }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func height(width: CGFloat) -> CGFloat {
    max(loading.size(for: width).height, cancel?.height(width: width) ?? 0)
  }

  override func layout() {
    super.layout()
    let l = loading.size(for: bounds.width)
    loading.frame = CGRect(x: 0, y: (bounds.height - l.height) / 2, width: l.width, height: l.height)
    guard let cancel else { return }
    let c = cancel.fittingSize
    let ch = cancel.height(width: c.width)
    cancel.frame = CGRect(x: l.width + Self.gap, y: (bounds.height - ch) / 2, width: c.width, height: ch)
  }
}

/// An underlined gray link (12.5 pt, or `size`): "Send a new code", "Use a different email", "Skip", "Cancel".
@MainActor
final class SignInLink: NSView, ListRow {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let label = Label(labelWithString: "")
  private let action: () -> Void
  /// Off (`.disabled`): the arrow instead of the pointing hand, and clicks do nothing; how it looks then is its owner's.
  var isEnabled = true { didSet { if isEnabled != oldValue { Pointer.refresh(self) } } }

  init(title: String, size: CGFloat = 12.5, action: @escaping () -> Void) {
    self.action = action
    super.init(frame: .zero)
    label.attributedStringValue = NSAttributedString(string: title, attributes: [.font: DewType.font(size),
                                                                                 .underlineStyle: NSUnderlineStyle.single.rawValue,
                                                                                 .foregroundColor: NSColor.secondaryLabelColor])
    addSubview(label)
    setAccessibilityRole(.button)
    setAccessibilityElement(true)
    setAccessibilityLabel(title)
    Pointer.button(self) { [weak self] in self?.isEnabled ?? false }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  func tagE2E(_ id: String) {
    setAccessibilityIdentifier(id)
    ViewAnchors.tag(self, id)
  }

  override var fittingSize: NSSize {
    let s = label.intrinsicContentSize
    return NSSize(width: s.width - 4, height: s.height)
  }

  func height(width: CGFloat) -> CGFloat { ceil(label.intrinsicContentSize.height) }

  override func layout() {
    super.layout()
    let s = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: 0, width: s.width, height: s.height)
  }

  // Pointer action: none — a button
  override func mouseDown(with event: NSEvent) {}
  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard isEnabled else { return }
    if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
  }
}

/// A status under the email (an error, why the account was signed out) with the card's way on ("Skip for now",
/// "Not now") at the line's end.
@MainActor
final class SignInStatusLinkRow: NSView, ListRow {
  private let status: NSView
  private let link: SignInLink
  private static let gap: CGFloat = 14

  init(status: NSView, link: SignInLink) {
    self.status = status
    self.link = link
    super.init(frame: .zero)
    addSubview(status)
    addSubview(link)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  private var statusWidth: CGFloat { max(0, bounds.width - link.fittingSize.width - Self.gap) }

  private func statusHeight(_ width: CGFloat) -> CGFloat {
    (status as? ListRow)?.height(width: width) ?? status.fittingSize.height
  }

  func height(width: CGFloat) -> CGFloat {
    max(statusHeight(max(0, width - link.fittingSize.width - Self.gap)), link.height(width: width))
  }

  override func layout() {
    super.layout()
    // A link at the line's start (Back) keeps its own width: only the words take its clicks.
    let w = status is SignInLink ? min(statusWidth, status.fittingSize.width) : statusWidth
    status.frame = CGRect(x: 0, y: 0, width: w, height: statusHeight(w))
    let l = link.fittingSize
    link.frame = CGRect(x: bounds.width - l.width, y: 0, width: l.width, height: link.height(width: l.width))
  }
}

/// Links side by side, 14 pt apart.
@MainActor
final class SignInLinks: NSView, ListRow {
  private let links: [SignInLink]

  init(links: [SignInLink]) {
    self.links = links
    super.init(frame: .zero)
    for l in links { addSubview(l) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    NSSize(width: links.map { $0.fittingSize.width }.reduce(0, +) + CGFloat(max(0, links.count - 1)) * 14, height: links.map { $0.fittingSize.height }.max() ?? 0)
  }

  func height(width: CGFloat) -> CGFloat { fittingSize.height }

  override func layout() {
    super.layout()
    var x: CGFloat = 0
    for l in links {
      let s = l.fittingSize
      l.frame = CGRect(x: x, y: 0, width: s.width, height: s.height)
      x += s.width + 14
    }
  }
}

/// "© Computer Agent Labs, Inc. <year> · Privacy Policy" (11 pt, gray at 80 %; the policy in the default browser, or
/// `open`: the modal in the app opens it in a page).
@MainActor
final class SignInFooter: NSView {
  /// Takes the first click into a window that isn't key (`StandardButton`'s note).
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  private let label = Label(labelWithString: "")
  private let link = Label(labelWithString: "")
  var open: (() -> Void)?

  override init(frame: NSRect) {
    super.init(frame: frame)
    DewType.track(label, 11)
    label.stringValue = "© Computer Agent Labs, Inc. \(Calendar.current.component(.year, from: Date())) · "
    addSubview(label)
    setLink()
    // The link's string carries its font: made again at a new Text size.
    DewType.observe(self) { [weak self] in
      self?.setLink()
      self?.superview?.needsLayout = true
    }
    AccessibilityFixes.setIdentifier("signin.privacyPolicy", on: link)
    ViewAnchors.tag(link, "signin.privacyPolicy")
    addSubview(link)
    Pointer.button(link)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func setLink() {
    link.attributedStringValue = NSAttributedString(string: "Privacy Policy", attributes: [
      .font: DewType.font(11), .underlineStyle: NSUnderlineStyle.single.rawValue,
    ])
    needsLayout = true
  }

  override var isFlipped: Bool { true }

  override var fittingSize: NSSize {
    NSSize(width: label.intrinsicContentSize.width - 4 + link.intrinsicContentSize.width - 4, height: label.intrinsicContentSize.height)
  }

  override func layout() {
    super.layout()
    let color = NSColor.secondaryLabelColor.opacity(0.8)
    label.textColor = color
    link.textColor = color
    let ls = label.intrinsicContentSize
    label.frame = CGRect(x: -2, y: 0, width: ls.width, height: ls.height)
    let ks = link.intrinsicContentSize
    link.frame = CGRect(x: label.frame.maxX - 4, y: 0, width: ks.width, height: ks.height)
  }

  // Pointer action: none — a button
  override func mouseUp(with event: NSEvent) {
    guard link.frame.contains(convert(event.locationInWindow, from: nil)) else { return }
    if let open { open() } else { NSWorkspace.shared.open(DewURLs.privacyPolicy) }
  }
}

extension SignInCard {
  /// `WelcomeAppleWebView` in `RoundedRectangle(cornerRadius: 12)`, with a 1 pt primary 8 % `strokeBorder` over it.
  final class ApplePage: NSView {
    let webView: NSView
    private let line = CAShapeLayer()

    init(webView: NSView) {
      self.webView = webView
      super.init(frame: .zero)
      wantsLayer = true
      layer?.cornerRadius = 12
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = true
      addSubview(webView)
      line.fillColor = nil
      line.lineWidth = 1
      line.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeColor": NSNull()]
      layer?.addSublayer(line)
      ViewAnchors.tag(self, "signin.appleEmbedded")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
      super.layout()
      webView.frame = bounds
      line.zPosition = 1
      line.frame = bounds
      line.path = Shapes.continuous(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 11.5)
      line.strokeColor = NSColor.labelColor.opacity(0.08).cgColor(in: effectiveAppearance)
    }

    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      needsLayout = true
    }
  }
}
