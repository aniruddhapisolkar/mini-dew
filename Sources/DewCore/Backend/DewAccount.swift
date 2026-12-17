import Foundation
import Observation

/// The Dew account: sign-in with an emailed code or link, Apple or Google; the hourly check-in; and log out.
///
/// Signing in or out never deletes workspaces and pages, and each account's are its own: a session runs only on its own
/// account's data (`accountData`; a session for another account opens in a launch of its own). The session token is
/// kept in the Mac's `DewTokenStore`; the rest of the profile (email, name…) in the Mac's defaults so it shows at
/// launch before the check-in answers. Failures are reported (`signInStep = .failed`, `lastError`).
@MainActor
@Observable
public final class DewAccount {
  /// What the Account tab and the check-in know about the signed-in user.
  public struct Profile: Codable, Equatable, Sendable {
    public var userID: String?
    public var email: String
    public var name: String
    public var signInMethod: DewSignInMethod?
    public var profileURL: URL?
    public var providers: [DewSignInMethod] = []
    /// The account's other yes/no facts from the server (`DewUser.accountMarks`), kept as they came.
    public var accountMarks: [String: Bool] = [:]
    /// When the account was made (the server's `createdAt`).
    public var createdAt: Date?
    /// The server's: setup finished on some Mac, and a synced library (`DewUser`); nil from a server before the flag.
    public var setupFinished: Bool?
    public var hasSyncedLibrary: Bool?
    /// The server's test-cohort flags for the account (`DewFlag`), as of its last answer: kept with the profile so a
    /// launch shows what the account has before its check-in. Nil: no answer since this build (a profile cached before
    /// flags).
    public var flags: [String]?

    public init(userID: String? = nil, email: String, name: String = "", signInMethod: DewSignInMethod? = nil) {
      self.userID = userID
      self.email = email
      self.name = name
      self.signInMethod = signInMethod
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
      case userID, email, name, signInMethod, profileURL, providers, createdAt, setupFinished, hasSyncedLibrary, flags
    }

    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      userID = try? c.decodeIfPresent(String.self, forKey: .userID)
      email = (try? c.decode(String.self, forKey: .email)) ?? ""
      name = (try? c.decode(String.self, forKey: .name)) ?? ""
      signInMethod = try? c.decodeIfPresent(DewSignInMethod.self, forKey: .signInMethod)
      profileURL = try? c.decodeIfPresent(URL.self, forKey: .profileURL)
      providers = ((try? c.decodeIfPresent([String].self, forKey: .providers)) ?? nil)?.compactMap(DewSignInMethod.init(rawValue:)) ?? []
      accountMarks = AccountMarks.decode(decoder, besides: CodingKeys.self)
      setupFinished = (try? c.decodeIfPresent(Bool.self, forKey: .setupFinished)) ?? nil
      hasSyncedLibrary = (try? c.decodeIfPresent(Bool.self, forKey: .hasSyncedLibrary)) ?? nil
      flags = (try? c.decodeIfPresent([String].self, forKey: .flags)) ?? nil
      createdAt = try? c.decodeIfPresent(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: any Encoder) throws {
      try AccountMarks.encode(accountMarks, to: encoder)
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encodeIfPresent(userID, forKey: .userID)
      try c.encode(email, forKey: .email)
      try c.encode(name, forKey: .name)
      try c.encodeIfPresent(signInMethod, forKey: .signInMethod)
      try c.encodeIfPresent(profileURL, forKey: .profileURL)
      try c.encode(providers, forKey: .providers)
      try c.encodeIfPresent(createdAt, forKey: .createdAt)
      try c.encodeIfPresent(setupFinished, forKey: .setupFinished)
      try c.encodeIfPresent(hasSyncedLibrary, forKey: .hasSyncedLibrary)
      try c.encodeIfPresent(flags, forKey: .flags)
    }

    public func has(_ flag: DewFlag) -> Bool { flags?.contains(flag.rawValue) == true }

    /// A djb2 variant: picks the avatar color from the email.
    public static func strHash(_ string: String) -> Int {
      var result = UInt64(5381)
      for byte in string.utf8 { result = 127 &* (result & 0x00ff_ffff_ffff_ffff) &+ UInt64(byte) }
      return Int(truncatingIfNeeded: result)
    }

    /// "<first letter>.circle.fill" (the profile icon's fallback).
    public var initialSymbol: String {
      guard let first = (name.isEmpty ? email : name).lowercased().first, first.isLetter, first.isASCII else { return "person.circle.fill" }
      return "\(first).circle.fill"
    }
  }

  public enum SignInStep: Equatable, Sendable {
    case idle
    /// A request is running ("Loading…").
    case working
    /// The email went out: type its 6-digit code (or open its link).
    case waitingForCode(email: String)
    /// A new account without a name: "How should we call you?" (signed in already).
    case askForName
    case failed(String)
    /// A sign-in link arrived from a page or another app (not typed by the user): "Sign in as <email>?" — a page must
    /// never switch the account by itself.
    case confirmLink(email: String, link: DewMagicLink)
  }

  /// Whether a Dew Agent feature may run now.
  public enum DewAgentAuthorization: Equatable, Sendable {
    case allowed
    case signedOut
  }

  public let api: DewAPIClient
  @ObservationIgnored let tokenStore: any DewTokenStore
  @ObservationIgnored let defaults: UserDefaults

  public private(set) var profile: Profile?
  public private(set) var isSignedIn = false
  public private(set) var signInStep: SignInStep = .idle
  /// Why the last code didn't sign in, or a new code couldn't be sent, under the code field. The step stays
  /// `.waitingForCode`: a typo costs one of the code's tries, not the screen.
  public private(set) var codeError: String?
  /// A code is being checked (the code screen stays up meanwhile).
  public private(set) var isSubmittingCode = false
  /// "Send a new code" worked.
  public private(set) var codeResent = false
  /// Skip's save of the mascot's name, while it goes: whatever names the account next waits for it.
  @ObservationIgnored private(set) var mascotNameSave: Task<Void, Never>?
  /// The session in which Skip gave the account its mascot's name.
  @ObservationIgnored private(set) var mascotNamedSession: String?
  /// The name typed on "How should we call you?" is being saved (the step stays `.askForName` meanwhile).
  public private(set) var isSavingName = false
  /// Why the name couldn't be saved, under the name field: the step stays, so it can be tried again or skipped.
  public private(set) var nameError: String?
  /// Today's Dew Agent use (from the check-in).
  public private(set) var dewAgentUsage: DewAgentUsage?
  /// The plan and credits, only while billing is on for the account. Nil: nothing of billing
  /// shows. Turned on by a check-in or `GET /v1/billing` that has it; turned off only by the server's 404 `billing_off`
  /// (`turnBillingOff`) or signing out. A check-in without it while it's on doesn't turn it off (the server leaves it out
  /// when its billing provider doesn't answer): `onBillingMissing` asks `GET /v1/billing` instead. Not kept between
  /// launches: it comes with the launch's check-in.
  public private(set) var billing: DewBilling?
  /// A check-in came without `billing` while it was on (a refresh settles it).
  @ObservationIgnored public var onBillingMissing: (@MainActor () -> Void)?
  /// The plan and credits were heard again (a check-in with them, a purchase, a 402): paused runs look whether
  /// credits are back.
  @ObservationIgnored public var onBillingChanged: (@MainActor () -> Void)?
  /// The last check-in came without `billing` (the server couldn't read it): what's here may be old.
  @ObservationIgnored public private(set) var billingUnread = false
  public private(set) var isCheckingIn = false
  /// Last background failure (check-in), for the Account tab.
  public private(set) var lastError: String?
  /// Why the session ended when the server ended it ("Sign in again").
  public private(set) var signedOutReason: String?

  @ObservationIgnored public private(set) var token: String?
  @ObservationIgnored private var timers: [Task<Void, Never>] = []
  /// Its data closed (`stop()`): a sync still running for it reads and writes nothing more (`ownsOpenData`).
  @ObservationIgnored private var isStopped = false
  @ObservationIgnored private var pendingLinkToken: String?
  @ObservationIgnored private var handledLinkTokens: [String: Date] = [:]
  @ObservationIgnored private var linkPromptDeclinedAt: Date?

  /// After a successful sign-in (`afterSignIn`) and after every check-in.
  @ObservationIgnored public var onUserRefreshed: ((_ user: DewUser, _ afterSignIn: Bool) -> Void)?
  @ObservationIgnored public var onSignedOut: (() -> Void)?
  /// A check-in found an account without a name ("How should we call you?").
  @ObservationIgnored public var onMissingName: (() -> Void)?
  /// The account folder this launch has open (`AccountData`). A session for another account never runs on it: the
  /// sign-in, or the check-in that names the account, hands it to a launch on that account's folder. Nil: the Mac's
  /// data isn't divided by account (automated runs, unit tests).
  @ObservationIgnored public var accountData: AccountData?

  /// The prefix of the Mac's sign-in settings below.
  public nonisolated static let defaultsPrefix = "dewAccount."
  public static let profileDefaultsKey = "dewAccount.profile"
  /// Accounts made on this Mac whose setup isn't finished (lowercased emails). It outlives sign-out, so signing out
  /// mid-setup and back in doesn't skip it.
  public static let newAccountsDefaultsKey = "dewAccount.newAccounts"
  public static let checkInInterval: TimeInterval = 60 * 60
  /// The account folders couldn't be written (`AccountSessionPlacement.unavailable`).
  nonisolated public static let dataUnavailableMessage = "Dew couldn't save your sign-in on this Mac. Check there's free disk space, then try again."
  /// Dew's session tokens. Anything else in the store isn't a Dew session (one an earlier build kept): signed out.
  public static let tokenPrefix = "dew_"

  public init(api: DewAPIClient, tokenStore: any DewTokenStore, defaults: UserDefaults, preloadedToken: String?? = nil) {
    self.api = api
    self.tokenStore = tokenStore
    self.defaults = defaults
    loadStoredSession(preloaded: preloadedToken)
  }

  /// The session in the token store. A token that isn't Dew's (not `dew_…`) is never sent: signed out, until a sign-in
  /// replaces it.
  private func loadStoredSession(preloaded: String?? = nil) {
    token = (preloaded ?? tokenStore.load()).flatMap { $0.hasPrefix(Self.tokenPrefix) ? $0 : nil }
    if token != nil {
      profile = defaults.data(forKey: Self.profileDefaultsKey).flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }
      isSignedIn = true
    }
  }

  /// Signed in, and the data this launch has open is the signed-in account's: what reads or writes the account's cloud
  /// session (sync) waits for this. False only while a stored session isn't placed yet (its first check-in places it).
  public var ownsOpenData: Bool {
    guard isSignedIn, token != nil, !isStopped else { return false }
    guard let accountData else { return true }
    return accountData.owns(profile?.userID)
  }

  /// At launch: check in with a stored session and start the timer.
  public func start() {
    guard token != nil else { return }
    startTimers()
    Task { await checkIn() }
  }

  /// Another account's data opens in this process: this object's check-ins stop (the next data's backend has its own).
  public func stop() {
    isStopped = true
    timers.forEach { $0.cancel() }
    timers = []
    accountData = nil
    onSignedOut = nil
    onUserRefreshed = nil
  }

  /// As at launch, from what's stored now.
  public func reloadStoredSession() {
    timers.forEach { $0.cancel() }
    timers = []
    profile = nil
    isSignedIn = false
    signedOutReason = nil
    lastError = nil
    loadStoredSession()
  }

  // MARK: Sign-in

  /// "Continue with email": mails a 6-digit code and a link.
  public func signIn(email rawEmail: String) async {
    let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    guard Self.isValidEmail(email) else {
      signInStep = .failed("Enter a valid email address.")
      return
    }
    // The person asked for this email: its link asks again, even within the minute after they declined a page's.
    linkPromptDeclinedAt = nil
    signInStep = .working
    clearCodeStatus()
    do {
      try await api.startEmailSignIn(email: email)
      signInStep = .waitingForCode(email: email)
    } catch {
      signInStep = .failed(Self.signInFailureMessage(error))
    }
  }

  /// The 6-digit code from the email.
  public func submitCode(_ rawCode: String) async {
    guard case .waitingForCode(let email) = signInStep, !isSubmittingCode else { return }
    let code = rawCode.filter(\.isNumber)
    guard code.count == 6 else { return }
    isSubmittingCode = true
    clearCodeStatus()
    defer { isSubmittingCode = false }
    do {
      try await finishSignIn(try await api.verifyEmail(email, code: code), method: .email)
    } catch {
      codeError = Self.signInFailureMessage(error, code: true)
    }
  }

  /// "Send a new code": the code screen stays up, whatever the answer.
  public func resendCode() async {
    guard case .waitingForCode(let email) = signInStep, !isSubmittingCode else { return }
    clearCodeStatus()
    do {
      try await api.startEmailSignIn(email: email)
      codeResent = true
    } catch {
      codeError = Self.signInFailureMessage(error)
    }
  }

  private func clearCodeStatus() {
    codeError = nil
    codeResent = false
  }

  public func signInWithApple(idToken: String, nonce: String, name: String?) async {
    signInStep = .working
    do {
      try await finishSignIn(try await api.signInWithApple(idToken: idToken, nonce: nonce, name: name), method: .apple)
    } catch {
      signInStep = .failed(Self.signInFailureMessage(error))
    }
  }

  /// "Continue with Google": the code Google sent back, for the server to exchange (`GoogleSignIn`).
  public func signInWithGoogle(_ grant: GoogleSignIn.Grant) async {
    signInStep = .working
    do {
      try await finishSignIn(try await api.signInWithGoogle(grant), method: .google)
    } catch {
      signInStep = .failed(Self.signInFailureMessage(error))
    }
  }

  /// "How should we call you?" after a new account's sign-in.
  /// The step stays `.askForName` while it saves: leaving it (`.working`) took the welcome window's card away mid-save
  /// (`requiresSignIn` holds the card only for that step), and a failure then (`.failed`) was never shown, signed in.
  public func continueSignIn(name: String) async {
    guard signInStep == .askForName, !isSavingName else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    isSavingName = true
    nameError = nil
    defer { isSavingName = false }
    do {
      try await updateName(trimmed)
      // Skipped, signed out or switched meanwhile: that already settled it.
      guard signInStep == .askForName else { return }
      signInStep = .idle
    } catch {
      guard signInStep == .askForName else { return }
      nameError = Self.signInFailureMessage(error)
    }
  }

  /// "Skip" on "What should we call you?": the account takes its mascot's pet name ("Nibbles", the member card's), so it's
  /// never nameless. A save that fails leaves it nameless, and the check-in asks later.
  public func skipName() {
    guard signInStep == .askForName else { return }
    nameError = nil
    signInStep = .idle
    // A typed name already on its way to the server stays the account's.
    guard !isSavingName else { return }
    let name = mascotName
    mascotNamedSession = token
    mascotNameSave = Task { [weak self] in
      try? await self?.updateName(name)
      self?.mascotNameSave = nil
    }
  }

  /// The pet name of the account's mascot (`MemberMascot`, from its user id): its name when the name step is skipped.
  public var mascotName: String { MemberMascot.name(MemberMascot.key(for: profile?.userID)) }

  /// A sign-in provider (Apple, Google) failed before reaching the server. Canceling isn't a failure.
  public func reportSignInFailure(_ error: any Error) {
    signInStep = Self.message(error).hasSuffix("was canceled.") ? .idle : .failed(Self.signInFailureMessage(error))
  }

  /// Not while a code is being checked: its answer belongs to the address on screen, and it may already have signed in.
  public func resetSignIn() {
    guard !isSubmittingCode else { return }
    clearCodeStatus()
    if case .confirmLink = signInStep {
      linkPromptDeclinedAt = Date()
      signInStep = .idle
      return
    }
    if signInStep == .askForName { return }
    if !isSignedIn || signInStep != .working { signInStep = .idle }
  }

  /// The email's link. `confirm`: the link didn't come from the user (a page, another app) — the server says which
  /// address it is for, then `signInStep = .confirmLink` waits for `confirmPendingLink()`; the link isn't used until
  /// then. Returns true once signed in with it.
  @discardableResult
  public func completeMagicLink(_ link: DewMagicLink, confirm: Bool = false) async -> Bool {
    // The same link seen twice (the engine asks once per load attempt, a second click): already done or under way. A
    // link is single-use for a minute (then it's a deliberate retry).
    if pendingLinkToken == link.token { return false }
    if confirm {
      // One question at a time, and none for a minute after the user declined one (a page can't nag).
      if case .confirmLink = signInStep { return false }
      if let declined = linkPromptDeclinedAt, Date().timeIntervalSince(declined) < 60 { return false }
    }
    if let handled = handledLinkTokens[link.token], Date().timeIntervalSince(handled) < 60 { return false }
    pendingLinkToken = link.token
    defer {
      pendingLinkToken = nil
      handledLinkTokens = handledLinkTokens.filter { Date().timeIntervalSince($0.value) < 60 }
      handledLinkTokens[link.token] = Date()
    }
    signInStep = .working
    do {
      if confirm {
        signInStep = .confirmLink(email: try await api.emailLinkInfo(link), link: link)
        return false
      }
      try await finishSignIn(try await api.verifyEmailLink(link), method: .email)
      return true
    } catch {
      signInStep = .failed(Self.signInFailureMessage(error, link: true))
      return false
    }
  }

  /// "Sign in as <email>" on a link that came from a page or another app.
  @discardableResult
  public func confirmPendingLink() async -> Bool {
    guard case .confirmLink(_, let link) = signInStep else { return false }
    signInStep = .working
    do {
      try await finishSignIn(try await api.verifyEmailLink(link), method: .email)
      return true
    } catch {
      signInStep = .failed(Self.signInFailureMessage(error, link: true))
      return false
    }
  }

  /// Keeps the session the server gave, then checks in. A session for an account whose data isn't the open data is
  /// kept for the launch that opens it, and isn't signed in here.
  func finishSignIn(_ signIn: DewAPIClient.SignIn, method: DewSignInMethod) async throws {
    let previousToken = token
    let placement = accountData?.place(accountID: signIn.user.id, email: signIn.user.email, token: signIn.token) ?? .here
    if placement == .unavailable {
      // Neither here nor in another launch: the session isn't kept (and ends on the server).
      Task { [api] in try? await api.logOut(token: signIn.token) }
      throw AccountDataUnavailableError()
    }
    if placement == .elsewhere {
      try keep(signIn.token)
      if let previousToken, previousToken != signIn.token { Task { [api] in try? await api.logOut(token: previousToken) } }
      var p = Profile(userID: signIn.user.id, email: signIn.user.email, name: signIn.user.name, signInMethod: method)
      apply(signIn.user, to: &p)
      if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: Self.profileDefaultsKey) }
      rememberOnMac(p)
      if signIn.isNew { newAccounts.insert(signIn.user.email.lowercased()) }
      // Its data opens next: the sign-in is told as that account's once it has, if its own switch is on
      // (docs/analytics.md).
      Analytics.capture(.signedIn(method: method.rawValue), asAccount: signIn.user.id)
      handOff()
      return
    }
    try keep(signIn.token)
    token = signIn.token
    if let previousToken, previousToken != signIn.token { Task { [api] in try? await api.logOut(token: previousToken) } }
    var p = Profile(userID: signIn.user.id, email: signIn.user.email, name: signIn.user.name, signInMethod: method)
    apply(signIn.user, to: &p)
    profile = p
    persistProfile()
    if signIn.isNew { newAccounts.insert(signIn.user.email.lowercased()) }
    isSignedIn = true
    signedOutReason = nil
    lastError = nil
    // A name step a session before this one left with an error (signed out without Skip) starts clean.
    nameError = nil
    Analytics.capture(.signedIn(method: method.rawValue))
    signInStep = signIn.user.name.trimmingCharacters(in: .whitespaces).isEmpty ? .askForName : .idle
    startTimers()
    // The sign-in answer has no cloud-session head: the check-in brings it, then the app hears of the user.
    if let checkIn = try? await api.me(token: signIn.token), token == signIn.token {
      apply(checkIn)
      onUserRefreshed?(checkIn.user, true)
    } else {
      onUserRefreshed?(signIn.user, true)
    }
  }

  // MARK: Check-in

  /// `GET /v1/me` at launch and hourly: the account, its cloud session's head and today's Dew Agent use. A refused token
  /// (401) ends the session; network errors keep the cached profile.
  public func checkIn() async {
    guard let token, !isCheckingIn, !isStopped else { return }
    isCheckingIn = true
    defer { isCheckingIn = false }
    // The answer is about `token` only: a sign-in meanwhile (which ends the session before it, so this one answers 401),
    // a Log out, or another account's data opening (`stop()`) leaves it nothing to change, the stored session above all.
    let current = { [weak self] in self?.token == token && self?.isStopped == false }
    do {
      let checkIn = try await api.me(token: token)
      guard current(), placeSession(of: checkIn.user, token: token) else { return }
      apply(checkIn)
      lastError = nil
      onUserRefreshed?(checkIn.user, false)
      // Not while Skip's mascot name is on its way (this check-in may have started before it).
      if checkIn.user.name.trimmingCharacters(in: .whitespaces).isEmpty, mascotNameSave == nil {
        onMissingName?()
      }
    } catch let error as DewAPIError where error.isUnauthorized {
      guard current() else { return }
      logOut(reason: "Your Dew session ended. Sign in again.", notifyServer: false)
    } catch {
      guard current() else { return }
      lastError = Self.message(error)
    }
  }

  /// The check-in's account and cloud-session head (sync ticks read the head from it).
  public func refreshUser() async throws -> DewUser {
    guard let token, !isStopped else { throw DewAPIError.notSignedIn }
    let checkIn: DewCheckIn
    do {
      checkIn = try await api.me(token: token)
    } catch let error as DewAPIError where error.isUnauthorized {
      if token == self.token, !isStopped { logOut(reason: "Your Dew session ended. Sign in again.", notifyServer: false) }
      throw error
    }
    if token == self.token, !isStopped {
      // Not placed here (handed to its own data, or the folders couldn't be written): the session isn't this data's, but
      // the server didn't end it, so it isn't logged out.
      guard placeSession(of: checkIn.user, token: token) else { throw DewAPIError.notSignedIn }
      apply(checkIn)
    }
    return checkIn.user
  }

  /// "How should we call you?" (`PATCH /v1/me {name}`).
  public func updateName(_ name: String) async throws {
    guard let token else { throw DewAPIError.notSignedIn }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let user = try await api.updateProfile(name: trimmed, token: token)
    if var p = profile, token == self.token { apply(user, to: &p); profile = p; persistProfile() }
  }

  /// "Set as Profile Photo" in an image's menu (`PATCH /v1/me {pictureUrl}`).
  public func updateProfilePicture(_ url: URL) async throws {
    guard let token else { throw DewAPIError.notSignedIn }
    guard url.scheme?.lowercased() == "https" else { throw DewAPIError.invalidInput("Only images on https pages can be your profile photo.") }
    let user = try await api.updateProfile(pictureURL: url, token: token)
    if var p = profile, token == self.token { apply(user, to: &p); profile = p; persistProfile() }
  }

  // MARK: Dew Agent

  /// Signed in: allowed (the server keeps the daily budget and says when it's spent).
  public func authorizeDewAgent() async -> DewAgentAuthorization {
    token == nil ? .signedOut : .allowed
  }

  // MARK: Setup

  /// The signed-in account was made here (the server said it was new) and hasn't finished setup on this Mac.
  public var isNewAccount: Bool {
    guard isSignedIn, let email = profile?.email.lowercased() else { return false }
    return newAccounts.contains(email)
  }

  /// Saves a session the server just gave. One the Keychain won't keep ends on the server (it couldn't be used again).
  private func keep(_ newToken: String) throws {
    do {
      try tokenStore.save(newToken)
    } catch {
      Task { [api] in try? await api.logOut(token: newToken) }
      throw error
    }
  }

  /// Setup is done on this Mac: from now on every account here is a returning one, and the account remembers it was
  /// set up (the server's flag: the next Mac it signs in on gets the short setup when it has a synced library).
  public func finishedSetup() {
    defaults.removeObject(forKey: Self.newAccountsDefaultsKey)
    reportSetupFinished()
  }

  /// Tells the server setup was finished (once: not when it already knows, nor when it has no such flag). Also for an
  /// account whose setup was finished on this Mac before the flag existed, at its check-in.
  public func reportSetupFinished() {
    guard let token, profile?.setupFinished == false else { return }
    Task { [api] in
      guard let user = try? await api.updateProfile(setupFinished: true, token: token), token == self.token, var p = profile else { return }
      apply(user, to: &p)
      profile = p
      persistProfile()
    }
  }

  /// How setup goes on this Mac for the signed-in account.
  public enum SetupRoute: Equatable, Sendable {
    /// Never finished anywhere (a new account, one brought over from SigmaOS, one left halfway on another Mac), or
    /// finished but with nothing synced: the whole setup.
    case full
    /// Finished on another Mac and its library is synced: its workspaces arrive by sync, so no import and no Pick your
    /// apps (nor the look and the basics: preferences sync too); the default browser, the Dock and the welcome.
    case short
    /// A server from before the flag: as before it, an account the server made at this sign-in goes through setup, any
    /// other skips it.
    case serverWithoutFlag
  }

  /// Nil signed out or before the first check-in.
  public var setupRoute: SetupRoute? {
    guard isSignedIn, let profile else { return nil }
    guard let finished = profile.setupFinished else { return .serverWithoutFlag }
    return finished && profile.hasSyncedLibrary == true ? .short : .full
  }

  private var newAccounts: Set<String> {
    get { Set(defaults.stringArray(forKey: Self.newAccountsDefaultsKey) ?? []) }
    set { defaults.set(newValue.sorted(), forKey: Self.newAccountsDefaultsKey) }
  }

  // MARK: Log out

  /// Keeps workspaces and pages ("You won't lose your workspaces and pages. Log back in at any time."). Ends the session
  /// on the server too, unless the server already ended it.
  public func logOut(reason: String? = nil, notifyServer: Bool = true) {
    // The person's own log out (no `reason`), told while the account is still known, so the event is its own
    // (docs/analytics.md). A session the server ended isn't one.
    if isSignedIn, reason == nil { Analytics.capture(.signedOut) }
    if notifyServer, let token { Task { [api] in try? await api.logOut(token: token) } }
    timers.forEach { $0.cancel() }
    timers = []
    tokenStore.delete()
    token = nil
    profile = nil
    dewAgentUsage = nil
    billing = nil
    isSignedIn = false
    signInStep = .idle
    nameError = nil
    signedOutReason = reason
    defaults.removeObject(forKey: Self.profileDefaultsKey)
    onSignedOut?()
    accountData?.signedOut(byUser: reason == nil)
  }

  // MARK: Delete account

  /// The account is being deleted (Settings › Account's row shows its progress).
  public private(set) var isDeletingAccount = false

  /// Settings › Account › Delete account (already confirmed): the server deletes the account, its sign-ins, sessions,
  /// synced records and reports (`DELETE /v1/me`), then this Mac signs out. Like Log out and Reset account, the
  /// workspaces and pages on this Mac stay, unless `removeHere`: then they go once the sign-out's switch has opened other
  /// data (`AccountData.accountWasDeleted`). On a failure nothing changes here and the error is thrown.
  public func deleteAccount(removeHere: Bool = false) async throws {
    guard let token, !isStopped else { throw DewAPIError.notSignedIn }
    isDeletingAccount = true
    defer { isDeletingAccount = false }
    try await api.deleteAccount(token: token)
    // Its data stays on this Mac, but it's no longer an account to sign back in to (the sign-in card's list).
    if let id = profile?.userID { accountData?.accountWasDeleted(id, removeHere: removeHere) }
    // The server ended every session with the account: nothing to tell it.
    if token == self.token { logOut(notifyServer: false) }
  }

  // MARK: Account data

  /// The stored session's account, as a check-in names it, against the open data: true when it runs here (the data is
  /// its own, or no account's and it has none on this Mac). Otherwise the session is handed to a launch on its own data.
  private func placeSession(of user: DewUser, token: String) -> Bool {
    guard let accountData, !accountData.owns(user.id) else { return true }
    switch accountData.place(accountID: user.id, email: user.email, token: token) {
    case .here: return true
    case .unavailable:
      // Not placed: it stays signed in on data no account owns, and nothing of the account's is synced
      // (`ownsOpenData`). The next check-in tries again; nothing relaunches.
      lastError = Self.dataUnavailableMessage
      return false
    case .elsewhere: break
    }
    var p = profile ?? Profile(email: user.email)
    apply(user, to: &p)
    if let data = try? JSONEncoder().encode(p) { defaults.set(data, forKey: Self.profileDefaultsKey) }
    handOff()
    return false
  }

  /// The stored session belongs on another account's data: nothing here is signed in to it any more (the token stays in
  /// the store for that launch), and the app opens that data (`AccountData.openElsewhere`). The card stays busy until
  /// then.
  private func handOff() {
    timers.forEach { $0.cancel() }
    timers = []
    token = nil
    profile = nil
    dewAgentUsage = nil
    billing = nil
    let wasSignedIn = isSignedIn
    isSignedIn = false
    signInStep = .working
    if wasSignedIn { onSignedOut?() }
    accountData?.openElsewhere?()
  }

  // MARK: Helpers

  private func apply(_ checkIn: DewCheckIn) {
    var p = profile ?? Profile(email: checkIn.user.email)
    apply(checkIn.user, to: &p)
    profile = p
    dewAgentUsage = checkIn.ai
    if let fresh = checkIn.billing {
      billing = fresh
      billingUnread = false
      onBillingChanged?()
    } else {
      billingUnread = true
      if billing != nil { onBillingMissing?() }
    }
    persistProfile()
  }

  /// A newer plan and credits (`GET /v1/billing`, a plan change, a 402): billing is on for the account.
  public func updateBilling(_ newer: DewBilling) {
    guard isSignedIn else { return }
    billing = newer
    billingUnread = false
    onBillingChanged?()
  }

  /// The server said billing is off for the account (404 `billing_off`): nothing of it shows.
  public func turnBillingOff() {
    billing = nil
  }

  private func apply(_ user: DewUser, to p: inout Profile) {
    p.userID = user.id
    if !user.email.isEmpty { p.email = user.email }
    p.name = user.name
    p.profileURL = user.pictureURL
    p.providers = user.providers
    p.accountMarks = user.accountMarks
    if let createdAt = user.createdAt { p.createdAt = createdAt }
    p.setupFinished = user.setupFinished
    p.hasSyncedLibrary = user.hasSyncedLibrary
    // Every answer says: one without them is a server that has none.
    p.flags = user.flags ?? []
  }

  /// The account as the server answered for `token`'s session, kept here (nothing when another session took over).
  func applyUser(_ user: DewUser, token: String) {
    if var p = profile, token == self.token { apply(user, to: &p); profile = p; persistProfile() }
  }

  /// The account as the server answered after bringing data over, for the same account (or one not known yet).
  func adoptImported(_ user: DewUser) {
    if var p = profile, p.userID == nil || p.userID == user.id { apply(user, to: &p); profile = p; persistProfile() }
  }

  private func persistProfile() {
    guard let profile, let data = try? JSONEncoder().encode(profile) else { return }
    defaults.set(data, forKey: Self.profileDefaultsKey)
    rememberOnMac(profile)
  }

  /// The account's name and how it signed in, kept with its data on this Mac for the sign-in card's list once it's
  /// signed out (`AccountData.remember`; Log out deletes the profile above).
  private func rememberOnMac(_ profile: Profile) {
    guard let id = profile.userID, !id.isEmpty else { return }
    accountData?.remember(accountID: id, name: profile.name, method: profile.signInMethod)
  }

  private func startTimers() {
    timers.forEach { $0.cancel() }
    timers = [
      Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(Self.checkInInterval)) } catch { return }
          await self?.checkIn()
        }
      },
    ]
  }

  public static func isValidEmail(_ string: String) -> Bool {
    string.range(of: #"^[A-Z0-9a-z._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,64}$"#, options: .regularExpression) != nil
  }

  /// An error as the person reads it (public for the app's Settings › Account, which says Delete account's).
  public static func message(_ error: any Error) -> String {
    (error as? DewAPIError)?.errorDescription ?? error.localizedDescription
  }

  /// What a failed sign-in says (`signInStep = .failed`): plain words. The server's messages are written for people, so
  /// they're shown as they are; the rest is said here. `link` / `code`: the email's link or code was refused.
  public static func signInFailureMessage(_ error: any Error, link: Bool = false, code: Bool = false) -> String {
    if error is AccountDataUnavailableError { return dataUnavailableMessage }
    if let error = error as? DewTokenStoreError { return error.errorDescription ?? "Something went wrong signing in. Please try again." }
    guard let error = error as? DewAPIError else {
      if error is URLError { return "Couldn't reach Dew. Check your internet connection and try again." }
      return "Something went wrong signing in. Please try again."
    }
    switch error {
    case .invalidInput(let reason):
      return reason
    case .transport:
      return "Couldn't reach Dew. Check your internet connection and try again."
    case .http(let status, _) where status == 429:
      return "Too many tries. Wait a few minutes, then try again."
    case .http(let status, _) where status >= 500:
      return "Dew is having trouble right now. Please try again in a few minutes."
    case .http(let status, _) where link && (400..<500).contains(status):
      return "This sign-in link has expired or was already used. Ask for a new one."
    case .http(let status, _) where code && (400..<500).contains(status):
      return "That code isn't right, or it has expired. Check the email or ask for a new one."
    case .http(_, let message?) where !message.isEmpty:
      return message
    case .appUpdateRequired:
      return error.errorDescription ?? "This version of Dew is too old. Update Dew to keep using it."
    case .http, .decoding, .notSignedIn, .aiOff, .aiHistory, .aiBusy, .outOfCredits, .planRequired, .dailyLimit:
      return "Something went wrong signing in. Please try again."
    }
  }
}

/// The account folders couldn't be written, so a sign-in couldn't be placed (`AccountSessionPlacement.unavailable`). A
/// passing condition (disk full, permissions), not the server's answer: callers that retry treat it as one to retry
/// (`DewAPIError.from` maps it to `.transport`).
public struct AccountDataUnavailableError: LocalizedError, Equatable, Sendable {
  public init() {}
  public var errorDescription: String? { DewAccount.dataUnavailableMessage }
}

/// The server's test-cohort flags the app knows: what an account in a cohort sees before
/// everyone. A flag decides what the app shows, never what the account may do.
public enum DewFlag: String, Sendable, CaseIterable {
  /// Settings › Advanced › "Classic sidebar" (`Preferences.classicSidebarShown`).
  case classicSidebar = "classic_sidebar"
  /// Settings › Advanced › "Developer mode" (`Preferences.developerModeShown`): QA tools for testers.
  case developer
}

extension DewAccount {
  /// The signed-in account's flags as the Mac last stored them (`profileDefaultsKey`), for a launch before the account
  /// is made. Empty when signed out; nil while not known (a profile cached before flags).
  public static func storedFlags(in defaults: UserDefaults) -> Set<String>? {
    guard let data = defaults.data(forKey: profileDefaultsKey), let profile = try? JSONDecoder().decode(Profile.self, from: data) else { return [] }
    return profile.flags.map(Set.init)
  }
}
