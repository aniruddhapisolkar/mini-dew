import Foundation

/// A site's passkey request (WebAuthn) that needs the person: a passkey on their phone (a QR code, then Bluetooth) or on
/// a security key (insert and touch, its PIN, which account). Chromium runs the request; Dew shows its steps as its own
/// card over the page instead of Chromium's dialog (Chromium patch 0029). `state` changes as the
/// request moves on (`onChange`). `onClose`: Chromium closed it (`succeeded`: the page got its passkey); answering does
/// nothing then. A request dropped open is canceled.
@MainActor public protocol PasskeyRequest: AnyObject {
  var state: PasskeyState { get }
  var onChange: (@MainActor () -> Void)? { get set }
  var onClose: (@MainActor (_ succeeded: Bool) -> Void)? { get set }
  /// Chromium closed it; `didSucceed`: with a passkey for the page.
  var isClosed: Bool { get }
  var didSucceed: Bool { get }
  /// False when its step doesn't offer `action` (or it is closed).
  @discardableResult func perform(_ action: PasskeyAction) -> Bool
  /// The PIN typed at `clientPinEntry` (the key's) or `clientPinSetup` / `clientPinChange` (the new one, already
  /// confirmed). Never logged.
  @discardableResult func enterPIN(_ pin: String) -> Bool
  /// The page's browser (nil: unknown): whose answers from Dew's store the card shows.
  var browser: BrowserID? { get }
}

extension PasskeyRequest {
  public var browser: BrowserID? { nil }
}

/// What the person can do on a passkey card (the engine checks it against the step).
public enum PasskeyAction: Equatable, Sendable {
  /// Cancel, Esc, Close: the page's request fails (`NotAllowedError`).
  case cancel
  /// Try Again, or back to the ways to sign in.
  case startOver
  /// Index into `PasskeyState.mechanisms`.
  case mechanism(Int)
  /// Index into `PasskeyState.accounts` (`selectAccount`).
  case account(Int)
  /// Index into `PasskeyState.accounts` (`preSelectAccount`).
  case preselectAccount(Int)
  case powerOnBluetooth
  case openBluetoothSettings
  /// Bluetooth is on now (turned on by hand).
  case bluetoothContinue
  /// A private workspace's note, accepted.
  case offTheRecordContinue
  case priorityConfirm
  case bioDone
  /// "Save" on Dew's save card (`chromeProfileCreatePasskey`): Dew's own store makes the passkey (patch 0067).
  case createPasskeyAccept

  /// The engine's number for it and its index (patch 0029's `DewWebAuthnAction`).
  public var engineCode: (action: Int, index: Int) {
    switch self {
    case .cancel: return (0, 0)
    case .startOver: return (1, 0)
    case .mechanism(let i): return (2, i)
    case .account(let i): return (3, i)
    case .powerOnBluetooth: return (4, 0)
    case .openBluetoothSettings: return (5, 0)
    case .bluetoothContinue: return (6, 0)
    case .offTheRecordContinue: return (7, 0)
    case .priorityConfirm: return (8, 0)
    case .bioDone: return (9, 0)
    case .preselectAccount(let i): return (10, i)
    case .createPasskeyAccept: return (11, 0)
    }
  }
}

/// A passkey request's step and what it shows (patch 0029's state: Chromium's `AuthenticatorRequestDialogModel`).
public struct PasskeyState: Sendable, Equatable {
  /// Chromium's step (`AuthenticatorRequestDialogModel::Step`); `other` for one Dew has no card for.
  public enum Step: String, Sendable, CaseIterable {
    case notStarted, mechanismSelection, selectPriorityMechanism
    case errorNoAvailableTransports, errorNoPasskeys, errorInternalUnrecognized
    case timedOut, keyNotRegistered, keyAlreadyRegistered, missingCapability, storageFull, closed
    case usbInsertAndActivate, blePowerOnAutomatic, blePowerOnManual, blePermissionMac, offTheRecordInterstitial
    case cableV2QRCode, cableV2Connecting, cableV2Connected, cableV2Error
    case clientPinChange, clientPinEntry, clientPinSetup, clientPinTapAgain
    case clientPinErrorSoftBlock, clientPinErrorHardBlock, clientPinErrorAuthenticatorRemoved
    case inlineBioEnrollment, retryInternalUserVerification, residentCredentialConfirmation
    case selectAccount, preSelectAccount
    /// Dew's own store's "Save a passkey?" (Chromium's platform create step, patch 0067).
    case chromeProfileCreatePasskey
    case other
  }

  /// One way to finish the request (`model->mechanisms`).
  public struct Mechanism: Sendable, Equatable {
    public enum Kind: String, Sendable {
      /// A phone or tablet (QR code).
      case hybrid
      case usb
      /// Apple Passwords and other providers through macOS's sheet.
      case icloud
      case `internal`, credential, password, enclave, transport, other
    }
    public var kind: Kind
    /// Chromium's label (English); Dew labels the kinds it knows itself. A passkey's: its user name.
    public var name: String
    public var displayName: String?
    /// A passkey row's keeper: "dew" (Dew's own store), "icloud", "phone", "other" (patch 0067).
    public var source: String?
    /// A passkey row's account (its user handle; one passkey per account and site in Dew's store; patch 0067).
    public var userHandle: Data?
    public init(kind: Kind, name: String = "", displayName: String? = nil, source: String? = nil, userHandle: Data? = nil) {
      self.kind = kind; self.name = name; self.displayName = displayName; self.source = source; self.userHandle = userHandle
    }
    /// One of Dew's own passkeys.
    public var isDewPasskey: Bool { kind == .credential && source == "dew" }
  }

  /// A passkey on a security key that holds several for the site.
  public struct Account: Sendable, Equatable {
    public var name: String
    public var displayName: String
    public init(name: String, displayName: String = "") { self.name = name; self.displayName = displayName }
  }

  public enum PINError: String, Sendable {
    case none, uvLocked, wrong, tooShort, invalidCharacters, sameAsCurrent, other
  }

  public var step: Step
  /// Chromium's number for the step (for logs when `step` is `other`).
  public var stepNumber: Int
  /// Creating a passkey (`navigator.credentials.create`), not signing in.
  public var isCreate: Bool
  /// The relying party: the site the passkey is for.
  public var rpID: String
  /// The caBLE QR code's text (`FIDO:/…`).
  public var qr: String?
  /// The QR card stands for a security key too ("Or insert your security key").
  public var securityKeyOnQR: Bool
  public var bluetoothOn: Bool
  public var offTheRecord: Bool
  /// Waiting on the engine: buttons other than Cancel are off.
  public var uiDisabled: Bool
  public var canTryAgain: Bool
  public var mechanisms: [Mechanism]
  public var priorityMechanism: Int?
  public var accounts: [Account]
  /// The account a create is for (patch 0067): what Dew's save card names.
  public var user: Account?
  public var pinMinLength: Int
  public var pinAttempts: Int?
  public var pinError: PINError
  public var uvAttempts: Int?
  public var bioSamplesRemaining: Int?
  public var bioSamples: Int?

  public init(step: Step, stepNumber: Int = 0, isCreate: Bool = false, rpID: String = "", qr: String? = nil,
              securityKeyOnQR: Bool = false, bluetoothOn: Bool = true, offTheRecord: Bool = false, uiDisabled: Bool = false,
              canTryAgain: Bool = true, mechanisms: [Mechanism] = [], priorityMechanism: Int? = nil, accounts: [Account] = [],
              user: Account? = nil, pinMinLength: Int = 4, pinAttempts: Int? = nil, pinError: PINError = .none, uvAttempts: Int? = nil,
              bioSamplesRemaining: Int? = nil, bioSamples: Int? = nil) {
    self.step = step; self.stepNumber = stepNumber; self.isCreate = isCreate; self.rpID = rpID; self.qr = qr
    self.securityKeyOnQR = securityKeyOnQR; self.bluetoothOn = bluetoothOn; self.offTheRecord = offTheRecord
    self.uiDisabled = uiDisabled; self.canTryAgain = canTryAgain; self.mechanisms = mechanisms
    self.priorityMechanism = priorityMechanism; self.accounts = accounts; self.user = user; self.pinMinLength = pinMinLength
    self.pinAttempts = pinAttempts; self.pinError = pinError; self.uvAttempts = uvAttempts
    self.bioSamplesRemaining = bioSamplesRemaining; self.bioSamples = bioSamples
  }

  /// Patch 0029's state JSON (`dew_webauthn_state`), parsed.
  public static func parse(_ d: [String: Any]) -> PasskeyState {
    func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
    let pin = d["pin"] as? [String: Any] ?? [:]
    let mechanisms = (d["mechanisms"] as? [[String: Any]] ?? []).map {
      Mechanism(kind: Mechanism.Kind(rawValue: $0["type"] as? String ?? "") ?? .other, name: $0["name"] as? String ?? "",
                displayName: $0["displayName"] as? String, source: $0["source"] as? String,
                userHandle: ($0["userId"] as? String).flatMap { Data(base64URLEncoded: $0) })
    }
    let user = (d["user"] as? [String: Any]).map {
      Account(name: $0["name"] as? String ?? "", displayName: $0["displayName"] as? String ?? "")
    }
    let accounts = (d["accounts"] as? [[String: Any]] ?? []).map {
      Account(name: $0["name"] as? String ?? "", displayName: $0["displayName"] as? String ?? "")
    }
    return PasskeyState(
      step: Step(rawValue: d["step"] as? String ?? "") ?? .other, stepNumber: int(d["stepNumber"]) ?? -1,
      isCreate: d["create"] as? Bool ?? false, rpID: d["rpId"] as? String ?? "", qr: (d["qr"] as? String).flatMap { $0.isEmpty ? nil : $0 },
      securityKeyOnQR: d["securityKeyOnQR"] as? Bool ?? false, bluetoothOn: d["bluetoothOn"] as? Bool ?? false,
      offTheRecord: d["offTheRecord"] as? Bool ?? false, uiDisabled: d["uiDisabled"] as? Bool ?? false,
      canTryAgain: d["canTryAgain"] as? Bool ?? true, mechanisms: mechanisms, priorityMechanism: int(d["priorityMechanism"]),
      accounts: accounts, user: user, pinMinLength: int(pin["minLength"]) ?? 4, pinAttempts: int(pin["attempts"]),
      pinError: PINError(rawValue: pin["error"] as? String ?? "none") ?? .other, uvAttempts: int(d["uvAttempts"]),
      bioSamplesRemaining: int(d["bioSamplesRemaining"]), bioSamples: int(d["bioSamples"]))
  }

  /// The first way of `kind`.
  public func mechanism(_ kind: Mechanism.Kind) -> Int? { mechanisms.firstIndex { $0.kind == kind } }
}
