import Foundation

/// What a passkey card shows for a request's step: its icon, title, one line,
/// what sits under it and its buttons. Pure, so every step's copy is tested without a view (`PasskeyModalView` draws
/// it).
public struct PasskeyCard: Equatable, Sendable {
  public enum Content: Equatable, Sendable {
    case none
    /// The caBLE QR code, with "Or insert your security key" under it when `securityKey`.
    case qr(String, securityKey: Bool)
    case spinner
    /// The key's PIN (one field).
    case pinEntry
    /// A new PIN and its confirmation.
    case newPIN
    /// Accounts on a security key (`selectAccount`, `preSelectAccount`).
    case accounts([Row])
    /// Ways to finish the request (`mechanismSelection`).
    case mechanisms([Row])
  }

  public struct Row: Equatable, Sendable {
    public var icon: String
    public var title: String
    public var subtitle: String?
    public var action: PasskeyAction
    public init(icon: String, title: String, subtitle: String? = nil, action: PasskeyAction) {
      self.icon = icon; self.title = title; self.subtitle = subtitle; self.action = action
    }
  }

  public struct Button: Equatable, Sendable {
    public enum Role: Sendable { case main, secondary, cancel }
    public var title: String
    public var role: Role
    /// nil: the PIN fields' (the card checks them, then `enterPIN`).
    public var action: PasskeyAction?
    /// Close on a card with nothing left to do: Esc too.
    public var closes = false
    public init(_ title: String, _ role: Role, _ action: PasskeyAction?, closes: Bool = false) {
      self.title = title; self.role = role; self.action = action; self.closes = closes
    }
  }

  public var icon: String
  public var title: String
  public var text: String?
  /// `text` is an error (a wrong PIN).
  public var error: String?
  public var content: Content
  public var buttons: [Button]

  public init(icon: String, title: String, text: String? = nil, error: String? = nil, content: Content = .none,
              buttons: [Button]) {
    self.icon = icon; self.title = title; self.text = text; self.error = error; self.content = content; self.buttons = buttons
  }

  static let cancel = Button("Cancel", .cancel, .cancel)
  static let close = Button("Close", .main, .cancel, closes: true)
  static let tryAgain = Button("Try Again", .main, .startOver)

  /// The card for `state`; `succeeded`: the request is done with a passkey (shown for a moment before the card goes).
  /// `dew`: what Dew's own store last answered in this request (patch 0067), for the steps Chromium shares with
  /// security keys: "Already saved in Dew", or Touch ID canceled.
  public static func card(for state: PasskeyState, succeeded: Bool = false, dew: PasskeyService.Status? = nil) -> PasskeyCard {
    let site = state.rpID.isEmpty ? "this site" : state.rpID
    let create = state.isCreate
    if succeeded {
      return PasskeyCard(icon: "checkmark.circle.fill", title: create ? "Passkey saved" : "Signed in", buttons: [])
    }
    switch (state.step, dew) {
    case (.keyAlreadyRegistered, .excluded?):
      return PasskeyCard(icon: "checkmark.seal.fill", title: "Already saved in Dew",
                         text: "You have a passkey for \(site) in Dew. Sign in with it instead.", buttons: [close])
    case (.errorInternalUnrecognized, .denied?), (.keyNotRegistered, .denied?):
      return PasskeyCard(icon: "touchid", title: create ? "Passkey not saved" : "Not signed in",
                         text: "Touch ID was canceled.", buttons: [tryAgain, cancel])
    default:
      break
    }
    let tryAgainOrCancel = state.canTryAgain ? [tryAgain, cancel] : [close]
    let startTitle = create ? "Create a passkey for \(site)" : "Sign in to \(site) with a passkey"

    var card: PasskeyCard
    switch state.step {
    case .cableV2QRCode:
      // A key alone needs no button when the code's own note already says to insert it.
      let other = otherWay(state, besides: .hybrid)
      let keyOnQR = state.securityKeyOnQR && other?.title == securityKeyTitle
      card = PasskeyCard(icon: "person.badge.key.fill", title: startTitle,
                         text: create ? "Scan with your phone's camera to save it there." : "Scan with your phone's camera.",
                         content: state.qr.map { .qr($0, securityKey: state.securityKeyOnQR) } ?? .spinner,
                         buttons: [keyOnQR ? nil : other, cancel].compactMap { $0 })
    case .mechanismSelection:
      let dewPasskeys = state.mechanisms.contains { $0.isDewPasskey }
      card = PasskeyCard(icon: "person.badge.key.fill", title: dewPasskeys ? "Sign in to \(site)" : startTitle,
                         text: create ? "Where do you want to save it?" : dewPasskeys ? "Choose a passkey, or another way." : "Where is your passkey?",
                         content: .mechanisms(dewFirst(state.mechanisms).map { mechanismRow($1, index: $0, keyOnQR: state.securityKeyOnQR) }),
                         buttons: [cancel])
    case .selectPriorityMechanism:
      let priority = state.priorityMechanism.flatMap { state.mechanisms.indices.contains($0) ? state.mechanisms[$0] : nil }
      let name = priority.map { mechanismRow($0, index: 0, keyOnQR: state.securityKeyOnQR).title } ?? "your passkey"
      // One of Dew's own passkeys: the account it signs in as.
      // The phone in the sentence's own words, not its row's title case.
      let way = priority?.kind == .hybrid ? (state.securityKeyOnQR ? "a phone, tablet or security key" : "a phone or tablet")
        : literal(name)
      let text = priority?.isDewPasskey == true ? "As \(literal(name))? Dew asks for Touch ID." : "With \(way)?"
      card = PasskeyCard(icon: "person.badge.key.fill", title: create ? "Create a passkey for \(site)" : "Sign in to \(site)",
                         text: text,
                         buttons: [Button("Continue", .main, .priorityConfirm), Button("Other Ways", .secondary, .startOver), cancel])
    case .chromeProfileCreatePasskey:
      let account = state.user.map { $0.name.isEmpty ? $0.displayName : $0.name } ?? ""
      card = PasskeyCard(icon: "person.badge.key.fill", title: "Save a passkey for \(site)?",
                         text: (account.isEmpty ? "" : "\(literal(account)) · ") + "Saved in Dew. You sign in with Touch ID."
                           + (state.offTheRecord ? " It stays in Dew after you close this workspace." : ""),
                         buttons: [Button("Save", .main, .createPasskeyAccept), Button("Other Ways", .secondary, .startOver), cancel])
    case .usbInsertAndActivate:
      card = PasskeyCard(icon: "key.horizontal.fill",
                         title: create ? "Use your security key" : "Sign in to \(site)",
                         text: create ? "Insert it and touch it to save a passkey for \(site)." : "Insert your security key and touch it.",
                         buttons: [otherWay(state, besides: .usb), cancel].compactMap { $0 })
    case .blePowerOnAutomatic, .blePowerOnManual:
      let manual = state.step == .blePowerOnManual
      let go = state.bluetoothOn ? Button("Continue", .main, .bluetoothContinue)
        : manual ? nil : Button("Turn On", .main, .powerOnBluetooth)
      card = PasskeyCard(icon: "antenna.radiowaves.left.and.right", title: "Turn on Bluetooth",
                         text: (manual && !state.bluetoothOn ? "Turn it on in Control Center. " : "")
                           + (create ? "Your phone uses it to save your passkey for \(site)." : "Your phone uses it to sign you in to \(site)."),
                         buttons: [go, otherWay(state, besides: .hybrid), cancel].compactMap { $0 })
    case .blePermissionMac:
      card = PasskeyCard(icon: "antenna.radiowaves.left.and.right", title: "Let Dew use Bluetooth",
                         text: "Your phone needs it to sign you in. Turn on Dew in Privacy & Security › Bluetooth, then try again.",
                         buttons: [Button("Open System Settings", .main, .openBluetoothSettings), cancel])
    case .offTheRecordInterstitial:
      card = PasskeyCard(icon: "eye.slash.fill", title: "You're in a private workspace",
                         text: create ? "A passkey you save on your phone stays there after you close this workspace."
                           : "Your phone can keep a record of this sign-in after you close this workspace.",
                         buttons: [Button("Continue", .main, .offTheRecordContinue), cancel])
    case .cableV2Connecting:
      card = PasskeyCard(icon: "iphone.radiowaves.left.and.right", title: "Connecting to your phone…",
                         text: "Keep it near this Mac.", content: .spinner, buttons: [cancel])
    case .cableV2Connected:
      card = PasskeyCard(icon: "iphone", title: "Continue on your phone",
                         text: create ? "Follow the steps on your phone to save a passkey for \(site)."
                           : "Follow the steps on your phone to sign in to \(site).",
                         buttons: [cancel])
    case .cableV2Error:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "Couldn't reach your phone",
                         text: "Turn on Bluetooth on both, keep your phone close and scan again.", buttons: tryAgainOrCancel)
    case .clientPinEntry:
      card = PasskeyCard(icon: "lock.fill", title: "Enter your security key's PIN", error: pinError(state), content: .pinEntry,
                         buttons: [Button("Continue", .main, nil), cancel])
    case .clientPinSetup:
      card = PasskeyCard(icon: "lock.fill", title: "Create a PIN for your security key",
                         text: "\(site) needs one. Use at least \(state.pinMinLength) characters.", error: pinError(state),
                         content: .newPIN, buttons: [Button("Create PIN", .main, nil), cancel])
    case .clientPinChange:
      card = PasskeyCard(icon: "lock.rotation", title: "Choose a new PIN",
                         text: create ? "Your security key asks for one before it saves a passkey." : "Your security key asks for one before you sign in.",
                         error: pinError(state), content: .newPIN, buttons: [Button("Change PIN", .main, nil), cancel])
    case .clientPinTapAgain:
      card = PasskeyCard(icon: "hand.tap.fill", title: "Touch your security key again",
                         text: create ? "To save the passkey." : "To finish signing in.", buttons: [cancel])
    case .clientPinErrorSoftBlock:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "Too many wrong PINs",
                         text: "Remove your security key, insert it again and try once more.", buttons: tryAgainOrCancel)
    case .clientPinErrorHardBlock:
      card = PasskeyCard(icon: "lock.trianglebadge.exclamationmark.fill", title: "Your security key is locked",
                         text: "Too many wrong PINs. Reset it with its maker's app to use it again. Resetting erases its passkeys.",
                         buttons: [close])
    case .clientPinErrorAuthenticatorRemoved:
      card = PasskeyCard(icon: "key.horizontal", title: "Security key removed", text: "Insert it again to start over.",
                         buttons: tryAgainOrCancel)
    case .keyNotRegistered:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "No passkey on this key",
                         text: "It has none for \(site). Try another key or your phone.", buttons: tryAgainOrCancel)
    case .keyAlreadyRegistered:
      card = PasskeyCard(icon: "checkmark.seal.fill", title: "Already on this key",
                         text: "This key has a passkey for \(site). Sign in with it, or use another key.", buttons: tryAgainOrCancel)
    case .storageFull:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "Your security key is full",
                         text: "Remove passkeys you don't use with its maker's app, or use another key.", buttons: [close])
    case .missingCapability:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "This key won't work for \(site)",
                         text: "The site asks for something your key can't do. Try another key or your phone.", buttons: tryAgainOrCancel)
    case .timedOut:
      card = PasskeyCard(icon: "clock.fill", title: "\(site) stopped waiting", text: "Start again from the page.", buttons: [close])
    case .retryInternalUserVerification:
      card = PasskeyCard(icon: "touchid", title: "Try your fingerprint again",
                         text: "On your security key." + (state.uvAttempts.map { " \(tries($0)) left." } ?? ""), buttons: [cancel])
    case .inlineBioEnrollment:
      let remaining = state.bioSamplesRemaining
      card = PasskeyCard(icon: "touchid", title: remaining == 0 ? "Fingerprint added" : "Add a fingerprint to your key",
                         text: remaining == 0 ? nil : remaining.map { "Lift your finger and touch the sensor again. \($0) left." }
                           ?? "Touch the sensor on your security key.",
                         buttons: remaining == 0 ? [Button("Done", .main, .bioDone)] : [cancel])
    case .selectAccount, .preSelectAccount:
      let preselect = state.step == .preSelectAccount
      let rows = state.accounts.enumerated().map { index, account in
        Row(icon: "person.crop.circle.fill", title: account.displayName.isEmpty ? account.name : account.displayName,
            subtitle: account.displayName.isEmpty || account.displayName == account.name ? nil : account.name,
            action: preselect ? .preselectAccount(index) : .account(index))
      }
      card = PasskeyCard(icon: "person.2.fill", title: "Choose an account",
                         text: preselect ? "Passkeys for \(site)." : "Your security key has \(state.accounts.count) passkeys for \(site).",
                         content: .accounts(rows), buttons: [cancel])
    case .errorNoPasskeys:
      card = PasskeyCard(icon: "person.badge.key.fill", title: "No passkeys for \(site)",
                         text: "Save one on your phone or a security key first.", buttons: [close])
    case .errorNoAvailableTransports, .errorInternalUnrecognized, .residentCredentialConfirmation, .other, .notStarted, .closed:
      card = PasskeyCard(icon: "exclamationmark.triangle.fill", title: "Can't use a passkey here",
                         text: "Start again from the page.", buttons: [close])
    }
    // Waiting on the engine (the Bluetooth question, a slow key): only Cancel, and a spinner.
    if state.uiDisabled {
      card.buttons = card.buttons.contains { $0.action == .cancel && !$0.closes } ? [cancel] : [close]
      if card.content == .none { card.content = .spinner }
    }
    return card
  }

  static let securityKeyTitle = "Use a security key"

  /// The quiet way off a step that is one way to finish (a phone, a security key): the other way by name when it's
  /// the only one ("Use a phone instead", "Use a security key"), "Other Ways" back to the list when there are more or
  /// it has no short name, nothing when there's none.
  static func otherWay(_ state: PasskeyState, besides kind: PasskeyState.Mechanism.Kind) -> Button? {
    let others = state.mechanisms.enumerated().filter { $0.element.kind != kind }
    guard let first = others.first else { return nil }
    if others.count == 1 {
      switch first.element.kind {
      case .hybrid: return Button("Use a phone instead", .secondary, .mechanism(first.offset))
      case .usb: return Button(securityKeyTitle, .secondary, .mechanism(first.offset))
      default: break
      }
    }
    return Button("Other Ways", .secondary, .startOver)
  }

  /// A way to finish the request, as a row of the list.
  /// The ways in Chromium's order, Dew's own first (its store, or its passkeys), each keeping its index for its action.
  static func dewFirst(_ mechanisms: [PasskeyState.Mechanism]) -> [(Int, PasskeyState.Mechanism)] {
    let all = Array(mechanisms.enumerated())
    let dew = { (m: PasskeyState.Mechanism) in m.isDewPasskey || m.kind == .internal }
    return all.filter { dew($0.element) }.map { ($0.offset, $0.element) } + all.filter { !dew($0.element) }.map { ($0.offset, $0.element) }
  }

  /// `keyOnQR`: Chromium folded the security key into the phone's QR step (`securityKeyOnQR`), so the phone row
  /// names it, as Chrome's does.
  static func mechanismRow(_ mechanism: PasskeyState.Mechanism, index: Int, keyOnQR: Bool = false) -> Row {
    let action = PasskeyAction.mechanism(index)
    switch mechanism.kind {
    case .hybrid: return Row(icon: "iphone", title: keyOnQR ? "Phone, tablet or security key" : "Phone or tablet", action: action)
    case .usb: return Row(icon: "key.horizontal.fill", title: "Security key", action: action)
    case .icloud: return Row(icon: "key.fill", title: "Passwords", subtitle: "On this Mac", action: action)
    case .credential:
      let shown = mechanism.displayName.flatMap { $0.isEmpty || $0 == mechanism.name ? nil : $0 }
      let keeper = mechanism.source == "dew" ? "Dew" : mechanism.source == "icloud" ? "Passwords" : nil
      let subtitle = [shown, keeper].compactMap { $0 }.joined(separator: " · ")
      return Row(icon: "person.crop.circle.fill", title: mechanism.name.isEmpty ? (shown ?? "Passkey") : mechanism.name,
                 subtitle: subtitle.isEmpty ? nil : subtitle, action: action)
    case .internal:
      // The Mac's platform authenticator is Dew's own store while patch 0067 is in.
      return Row(icon: "person.badge.key.fill", title: "Dew", subtitle: "Saved with your passwords", action: action)
    default: return Row(icon: "person.badge.key.fill", title: mechanism.name.isEmpty ? "Another way" : mechanism.name, action: action)
    }
  }

  /// A site's own words (an account's name) in the card's text, which the card draws as Markdown: every ASCII
  /// punctuation mark escaped (no emphasis, no [link](…)), and a word joiner (U+2060, unseen) after each "@", ":" and
  /// "." so Markdown's autolinks find no email or address in it.
  public static func literal(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
      if scalar.isASCII, CharacterSet.punctuationCharacters.union(.symbols).contains(scalar) { out.append("\\") }
      out.unicodeScalars.append(scalar)
      if scalar == "@" || scalar == ":" || scalar == "." { out.append("\u{2060}") }
    }
    return out
  }

  static func tries(_ count: Int) -> String { count == 1 ? "1 try" : "\(count) tries" }

  /// The engine's PIN error, said as Dew says it.
  static func pinError(_ state: PasskeyState) -> String? {
    switch state.pinError {
    case .none: return nil
    case .wrong:
      guard let attempts = state.pinAttempts, attempts <= 3 else { return "Wrong PIN." }
      return "Wrong PIN. \(tries(attempts)) left."
    case .tooShort: return "Use at least \(state.pinMinLength) characters."
    case .invalidCharacters: return "That PIN has characters a security key can't use."
    case .sameAsCurrent: return "Use a PIN different from your current one."
    case .uvLocked: return "Your fingerprint is locked. Enter your PIN."
    case .other: return "That PIN didn't work."
    }
  }

  /// The card's own check of a new PIN and its confirmation, before the engine sees it; nil when it's fine.
  public static func newPINProblem(_ pin: String, confirmation: String, minLength: Int) -> String? {
    if pin.count < minLength { return "Use at least \(minLength) characters." }
    if pin != confirmation { return "The PINs don't match." }
    return nil
  }
}
