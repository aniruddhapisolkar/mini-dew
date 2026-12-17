import Foundation

/// The person's say-so before a passkey is made or used: Touch ID, an Apple Watch or the Mac's password
/// (`LocalAuthenticator` in the app; an always-yes one in tests and E2E runs).
@MainActor public protocol PasskeyVerifying {
  /// The Mac can verify the person (a login password at least): `isUserVerifyingPlatformAuthenticatorAvailable`.
  var canVerify: Bool { get }
  /// "Dew wants to <reason>". False: the person said no or it failed.
  func verify(reason: String) async -> Bool
  /// The same, knowing the asking page and the site: the app's verifier asks in Dew's passkey card when the card that
  /// handed this request on is still up for that page (`verify(reason:)` otherwise, the default).
  func verify(_ verification: PasskeyVerification) async -> Bool
}

extension PasskeyVerifying {
  public func verify(_ verification: PasskeyVerification) async -> Bool { await verify(reason: verification.reason) }
}

/// What a create or sign-in asks the person to approve: macOS's words (`reason`), the site, the asking page (patch
/// 0067's `browserId`; nil when the engine didn't know it), whether it saves a passkey or signs in with one, and the
/// account: the one a create saves, or the one passkey a sign-in can use (nil when it could use several).
public struct PasskeyVerification: Sendable, Equatable {
  public var reason: String
  public var rpID: String
  public var browser: BrowserID?
  public var isCreate: Bool
  public var account: String?
  public init(reason: String, rpID: String, browser: BrowserID?, isCreate: Bool, account: String? = nil) {
    self.reason = reason; self.rpID = rpID.lowercased(); self.browser = browser; self.isCreate = isCreate
    self.account = account
  }
}

/// Touches given on Dew's passkey card before Chromium hands its request to the store (the card's first step: a touch
/// is its Save or Continue). Each is kept for `lifetime` and answers at most one question from the store: the same
/// page, site, kind and account the card showed. Anything else, or nothing in time, approves nothing: the store asks
/// as usual. The card drops its own when it goes or its request is canceled.
@MainActor public final class PasskeyPreApprovals {
  struct Approval {
    var rpID: String
    var browser: BrowserID
    var isCreate: Bool
    var account: String
    var owner: UUID
    var until: Date
  }
  private var approvals: [Approval] = []
  public var now: () -> Date = Date.init
  /// From the touch to the store's question is a moment (Chromium dispatches at once); this bounds a slow one.
  public static let lifetime: TimeInterval = 5

  public init() {}

  /// A touch on the card `owner` (its own token) approving this page's create or sign-in for `account` on `rpID`.
  public func approve(rpID: String, browser: BrowserID, isCreate: Bool, account: String, owner: UUID) {
    drop(owner: owner)
    approvals.append(Approval(rpID: rpID.lowercased(), browser: browser, isCreate: isCreate, account: account, owner: owner,
                              until: now().addingTimeInterval(Self.lifetime)))
  }

  /// The card whose touch answers this question, once: nil unless the page, site, kind and account all match one that
  /// hasn't expired.
  public func take(_ verification: PasskeyVerification) -> UUID? {
    let now = now()
    approvals.removeAll { $0.until <= now }
    guard let browser = verification.browser, let account = verification.account,
          let index = approvals.firstIndex(where: {
            $0.browser == browser && $0.rpID == verification.rpID && $0.isCreate == verification.isCreate && $0.account == account
          }) else { return nil }
    return approvals.remove(at: index).owner
  }

  /// The card went, or its request was canceled: its touch approves nothing.
  public func drop(owner: UUID) { approvals.removeAll { $0.owner == owner } }

  public var isEmpty: Bool { approvals.isEmpty }

  /// `owner`'s approval is here still (not taken, dropped or expired).
  public func holds(owner: UUID) -> Bool {
    let now = now()
    return approvals.contains { $0.owner == owner && $0.until > now }
  }
}

/// Chromium's calls into Dew's authenticator (patch 0067's handler: `list`, `make`, `get`), as JSON in and out, bytes
/// base64url. Chromium has checked the page's origin against the rpId and made clientDataJSON; this asks the person
/// (Touch ID) and answers with what `PasskeyAuthenticator` makes. The contract (both sides): docs/passkeys-dew-store.md,
/// "Engine calls".
@MainActor public final class PasskeyService {
  public let authenticator: PasskeyAuthenticator
  public var verifier: any PasskeyVerifying
  /// A passkey was saved or used (the card's "Passkey saved", Settings' list, account memory later).
  public var onSaved: (Passkey) -> Void = { _ in }
  public var onUsed: (Passkey) -> Void = { _ in }
  /// A create or sign-in was answered (`make`, `get`): the site, the asking page and how. Dew's passkey card that asked
  /// for Touch ID itself says "Passkey saved" / "Signed in" on `ok`, and goes on anything else.
  public var onAnswer: (_ rpID: String, _ browser: BrowserID?, _ status: Status) -> Void = { _, _, _ in }

  /// Sign-ins the person allowed Dew Agent (its Allow card, then Touch ID): the next sign-in with that passkey from Dew Agent's
  /// tab's page (its main frame, on the rpId: Chromium checked the page against it) takes it without asking again,
  /// once, before `until`. `verified`: the person was verified at the Allow (UV); false on a Mac that can't verify them,
  /// or for auto mode's sign-in, whose `verifyNow` (the person's card and Touch ID) a site that requires UV gets first.
  private struct Allowance {
    var rpID: String
    var credentialID: Data
    var browser: BrowserID
    var verified: Bool
    var verifyNow: (@MainActor () async -> Bool)?
    var until: Date
  }
  private var allowances: [Allowance] = []
  /// Sign-ins expected with a passkey (`expectUse`): their outcome once known, or who waits for it.
  private var expected: [UUID: (credentialID: Data, used: Bool?, resume: CheckedContinuation<Bool, Never>?)] = [:]
  public var now: () -> Date = Date.init

  public init(authenticator: PasskeyAuthenticator, verifier: any PasskeyVerifying) {
    self.authenticator = authenticator
    self.verifier = verifier
  }

  public enum Status: String, Sendable { case ok, noAlgorithm, excluded, notRecognized, denied, noAccount, error }

  /// What the store last answered a page for a site, and when: the passkey card says "Already saved in Dew" or "Touch
  /// ID was canceled" on the steps Chromium shares with security keys (`PasskeyCard.card(for:dew:)`). Keyed by the
  /// page's browser too, so another tab's request on the same site doesn't change this card.
  private static var lastAnswer: (rpID: String, browser: Int, status: Status, at: Date)?

  /// The store's answer to `browser`'s page for `rpID` in the last 30 s, unless it was a plain success.
  public static func recentStatus(for rpID: String, browser: BrowserID?, now: Date = Date()) -> Status? {
    guard let last = lastAnswer, last.rpID == rpID.lowercased(), last.browser == (browser?.rawValue ?? 0),
          now.timeIntervalSince(last.at) < 30, last.status != .ok else {
      return nil
    }
    return last.status
  }

  /// One engine call: `kind` is `list`, `make` or `get`.
  public func handle(kind: String, json: Data) async -> Data {
    guard let request = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
      return Self.answer(.error)
    }
    let answer: Data
    switch kind {
    case "list": return list(request)
    case "make": answer = await make(request)
    case "get": answer = await get(request)
    default: return Self.answer(.error)
    }
    if let rpID = request["rpId"] as? String,
       let status = ((try? JSONSerialization.jsonObject(with: answer)) as? [String: Any])?["status"] as? String {
      Self.lastAnswer = (rpID.lowercased(), Self.browser(request)?.rawValue ?? 0, Status(rawValue: status) ?? .error, Date())
      onAnswer(rpID.lowercased(), Self.browser(request), Status(rawValue: status) ?? .error)
    }
    return answer
  }

  // MARK: Dew Agent

  /// The person allowed Dew Agent one sign-in with this passkey (Allow, then Touch ID, `verified` when it ran): it is the
  /// user verification of the next sign-in on `rpID` with it from `browser`'s main frame.
  public func allowOnce(rpID: String, credentialID: Data, browser: BrowserID, verified: Bool,
                        verifyNow: (@MainActor () async -> Bool)? = nil, for duration: TimeInterval = 120) {
    allowances.removeAll { $0.until < now() || ($0.rpID == rpID.lowercased() && $0.credentialID == credentialID) }
    allowances.append(Allowance(rpID: rpID.lowercased(), credentialID: credentialID, browser: browser, verified: verified,
                                verifyNow: verifyNow, until: now().addingTimeInterval(duration)))
  }

  /// Takes back an allowance not used (the sign-in ended).
  public func revokeAllowance(credentialID: Data) { allowances.removeAll { $0.credentialID == credentialID } }

  /// Starts listening for the next sign-in with `credentialID` (before the page is asked, so none is missed).
  public func expectUse(of credentialID: Data) -> UUID {
    let token = UUID()
    expected[token] = (credentialID, nil, nil)
    return token
  }

  /// Stops listening without waiting (the sign-in didn't reach the page).
  public func stopExpecting(_ token: UUID) {
    expected.removeValue(forKey: token)?.resume?.resume(returning: false)
  }

  /// True once that sign-in succeeded, false when it failed or `timeout` passed first.
  public func waitForUse(_ token: UUID, timeout: Duration) async -> Bool {
    if let used = expected[token]?.used {
      expected[token] = nil
      return used
    }
    guard expected[token] != nil else { return false }
    let timer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard let self, let resume = self.expected[token]?.resume else { return }
      self.expected[token] = nil
      resume.resume(returning: false)
    }
    defer { timer.cancel() }
    return await withCheckedContinuation { expected[token]?.resume = $0 }
  }

  private func finishWaiters(credentialID: Data, used: Bool) {
    for (token, entry) in expected where entry.credentialID == credentialID && entry.used == nil {
      if let resume = entry.resume {
        expected[token] = nil
        resume.resume(returning: used)
      } else {
        expected[token]?.used = used
      }
    }
  }

  // MARK: Calls

  func list(_ r: [String: Any]) -> Data {
    guard let rpID = r["rpId"] as? String else { return Self.answer(.error) }
    guard let found = try? authenticator.passkeys(rpID: rpID, allowList: Self.ids(r["allow"])) else {
      return Self.answer(.error)
    }
    return Self.answer(.ok, ["passkeys": found.map(Self.user)])
  }

  func make(_ r: [String: Any]) async -> Data {
    guard let rpID = r["rpId"] as? String, let hash = Self.bytes(r["clientDataHash"]),
          let user = r["user"] as? [String: Any], let handle = Self.bytes(user["id"]) else { return Self.answer(.error) }
    let request = PasskeyAuthenticator.MakeRequest(
      rpID: rpID, clientDataHash: hash, userHandle: handle, userName: user["name"] as? String ?? "",
      displayName: user["displayName"] as? String ?? "", algorithms: (r["algorithms"] as? [NSNumber] ?? []).map(\.intValue),
      excludeList: Self.ids(r["exclude"]))
    guard authenticator.supports(request) else { return Self.answer(.noAlgorithm) }
    guard authenticator.store.canSave else { return Self.answer(.noAccount) }
    // A request the page or Chromium canceled during Touch ID saves nothing: a create replaces the account's old
    // passkey, which the site may still know.
    let ask = PasskeyVerification(reason: "save a passkey for \(rpID)", rpID: rpID, browser: Self.browser(r), isCreate: true,
                                  account: request.userName.isEmpty ? request.displayName : request.userName)
    guard let verified = await verify(uv: r["uv"] as? String, ask), !Task.isCancelled else {
      return Self.answer(.denied)
    }
    do {
      let created = try authenticator.makeCredential(request, userVerified: verified)
      onSaved(created.passkey)
      return Self.answer(.ok, ["authenticatorData": created.authenticatorData.base64URLEncoded,
                               "attestationObject": created.attestationObject.base64URLEncoded,
                               "credentialId": created.passkey.credentialID.base64URLEncoded])
    } catch let failure as PasskeyAuthenticator.Failure {
      return Self.answer(Self.status(failure))
    } catch {
      return Self.answer(.error)
    }
  }

  func get(_ r: [String: Any]) async -> Data {
    guard let rpID = r["rpId"] as? String, let hash = Self.bytes(r["clientDataHash"]) else { return Self.answer(.error) }
    var request = PasskeyAuthenticator.GetRequest(rpID: rpID, clientDataHash: hash, allowList: Self.ids(r["allow"]))
    // A passkey deleted since the account list showed it: say so before asking for Touch ID.
    guard let usable = try? authenticator.passkeys(rpID: rpID, allowList: request.allowList), !usable.isEmpty else {
      return Self.answer(.notRecognized)
    }
    let verified: Bool
    allowances.removeAll { $0.until < now() }
    let page = Self.browser(r)
    if r["mainFrame"] as? Bool == true, let page,
       let index = allowances.firstIndex(where: { a in
         a.rpID == rpID.lowercased() && a.browser == page && usable.contains { $0.credentialID == a.credentialID }
       }) {
      // Dew Agent's sign-in the person (or auto mode, on their words) allowed, on Dew Agent's page: that passkey only, and
      // the yes at the Allow was this one's. Never UV without a verification: a site that requires it gets the
      // person's card and Touch ID first (`verifyNow`), or is refused.
      let allowance = allowances.remove(at: index)
      var checked = allowance.verified
      if !checked, r["uv"] as? String == "required" {
        guard let verifyNow = allowance.verifyNow, await verifyNow(), !Task.isCancelled, verifier.canVerify else {
          finishWaiters(credentialID: allowance.credentialID, used: false)
          return Self.answer(.denied)
        }
        checked = true
      }
      request.allowList = [allowance.credentialID]
      verified = checked
    } else {
      // One passkey it can sign in with: macOS's sheet names its account ("Dew is trying to sign in to github.com as
      // octocat"), the one prompt a sign-in that skips Dew's card shows.
      let account = usable.count == 1 ? Self.sheetName(usable[0].userName) : nil
      let ask = PasskeyVerification(reason: "sign in to \(rpID)" + (account.map { " as \($0)" } ?? ""), rpID: rpID, browser: page,
                                    isCreate: false, account: usable.count == 1 ? usable[0].userName : nil)
      guard let asked = await verify(uv: r["uv"] as? String, ask), !Task.isCancelled else {
        for passkey in usable { finishWaiters(credentialID: passkey.credentialID, used: false) }
        return Self.answer(.denied)
      }
      verified = asked
    }
    do {
      let assertions = try authenticator.getAssertion(request, userVerified: verified)
      if assertions.count == 1 {
        onUsed(assertions[0].passkey)
        finishWaiters(credentialID: assertions[0].passkey.credentialID, used: true)
      }
      return Self.answer(.ok, ["assertions": assertions.map { a -> [String: Any] in
        ["authenticatorData": a.authenticatorData.base64URLEncoded, "signature": a.signature.base64URLEncoded,
         "credentialId": a.passkey.credentialID.base64URLEncoded, "user": Self.user(a.passkey)]
      }])
    } catch let failure as PasskeyAuthenticator.Failure {
      return Self.answer(Self.status(failure))
    } catch {
      return Self.answer(.error)
    }
  }

  /// The site's name for an account as plain words in macOS's Touch ID sheet: no line breaks, control or direction
  /// characters (nothing that rearranges or adds lines to the sheet's text), spaces collapsed, at most 64 characters;
  /// nil when nothing is left. The sheet draws plain text, so the card's Markdown escapes (`PasskeyCard.literal`) would
  /// show there as backslashes.
  static func sheetName(_ name: String) -> String? {
    let kept = name.unicodeScalars.map { scalar -> Character in
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator: return " "
      default: return Character(scalar)
      }
    }
    let words = String(kept).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    guard !words.isEmpty else { return nil }
    return words.count > 64 ? String(words.prefix(63)) + "…" : words
  }

  /// Touch ID for every create and sign-in (UV true). A Mac that can't verify the person goes on without it (UV
  /// false) unless the site requires it; nil: the person said no, or the site requires what the Mac can't do.
  func verify(uv: String?, _ ask: PasskeyVerification) async -> Bool? {
    guard !Task.isCancelled else { return nil }
    guard verifier.canVerify else { return uv == "required" ? nil : false }
    return await verifier.verify(ask) ? true : nil
  }

  // MARK: JSON

  static func status(_ failure: PasskeyAuthenticator.Failure) -> Status {
    switch failure {
    case .noCommonAlgorithm: return .noAlgorithm
    case .excluded: return .excluded
    case .notRecognized: return .notRecognized
    case .noAccount: return .noAccount
    case .keychain: return .error
    }
  }

  static func user(_ p: Passkey) -> [String: Any] {
    ["id": p.credentialID.base64URLEncoded, "userId": p.userHandle.base64URLEncoded, "name": p.userName,
     "displayName": p.displayName]
  }

  /// The asking page's browser (patch 0067's `browserId`; nil when the engine didn't know it).
  static func browser(_ r: [String: Any]) -> BrowserID? {
    (r["browserId"] as? Int).flatMap { $0 != 0 ? BrowserID($0) : nil }
  }

  static func bytes(_ value: Any?) -> Data? { (value as? String).flatMap { Data(base64URLEncoded: $0) } }
  static func ids(_ value: Any?) -> [Data] { (value as? [String] ?? []).compactMap { Data(base64URLEncoded: $0) } }

  static func answer(_ status: Status, _ fields: [String: Any] = [:]) -> Data {
    var body = fields
    body["status"] = status.rawValue
    return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(#"{"status":"error"}"#.utf8)
  }
}

extension PasskeyService: PasskeyStoreHost {
  public var canVerifyPerson: Bool { verifier.canVerify }
}
