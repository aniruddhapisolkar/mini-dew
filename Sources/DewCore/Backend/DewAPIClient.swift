import Foundation

/// Dew's own server:
/// - `Authorization: Bearer <session token>`;
/// - JSON bodies (camelCase) and answers; success is any 2xx;
/// - errors are `{"error": {"code", "message"}}` with a meaningful status, `message` written for people.
public struct DewAPIClient: Sendable {
  public let config: DewBackendConfig
  let transport: any DewHTTPTransport
  /// Settings › AI as requests see it: a request to a model goes only while its feature is on.
  public let aiGate: AIGate

  public init(config: DewBackendConfig, transport: any DewHTTPTransport = URLSessionDewTransport(), aiGate: AIGate = AIGate()) {
    self.config = config
    self.transport = AIGatedTransport(base: transport, gate: aiGate)
    self.aiGate = aiGate
  }

  // MARK: Sign-in

  /// What every sign-in answers: the session token, the account, and whether it was just made.
  public struct SignIn: Decodable, Sendable, Equatable {
    public var token: String
    public var user: DewUser
    public var isNew: Bool
  }

  /// `POST /v1/auth/email/start {email}`: mails a 6-digit code and a sign-in link (the same answer for any address).
  public func startEmailSignIn(email: String) async throws {
    struct Body: Encodable { let email: String }
    _ = try await send(json("POST", "/v1/auth/email/start", body: Body(email: email)))
  }

  /// `POST /v1/auth/email/verify {email, code}`.
  public func verifyEmail(_ email: String, code: String) async throws -> SignIn {
    struct Body: Encodable { let email: String; let code: String }
    return try Self.decode(SignIn.self, try await send(json("POST", "/v1/auth/email/verify", body: Body(email: email, code: code))))
  }

  /// `POST /v1/auth/email/verify {linkToken}`: the emailed link (used up).
  public func verifyEmailLink(_ link: DewMagicLink) async throws -> SignIn {
    struct Body: Encodable { let linkToken: String }
    return try Self.decode(SignIn.self, try await send(json("POST", "/v1/auth/email/verify", body: Body(linkToken: link.token))))
  }

  /// `POST /v1/auth/email/link-info {linkToken}` → the address a link signs in to, without using it up.
  public func emailLinkInfo(_ link: DewMagicLink) async throws -> String {
    struct Body: Encodable { let linkToken: String }
    struct Response: Decodable { let email: String }
    return try Self.decode(Response.self, try await send(json("POST", "/v1/auth/email/link-info", body: Body(linkToken: link.token)))).email
  }

  /// `POST /v1/auth/apple {idToken, nonce, name?}` (the server checks the token with Apple's keys).
  public func signInWithApple(idToken: String, nonce: String, name: String?) async throws -> SignIn {
    struct Body: Encodable { let idToken: String; let nonce: String; let name: String? }
    return try Self.decode(SignIn.self, try await send(json("POST", "/v1/auth/apple", body: Body(idToken: idToken, nonce: nonce, name: name))))
  }

  /// `POST /v1/auth/google/code {code, codeVerifier, nonce}`: Google's code, which the server exchanges with its own
  /// client (`GoogleSignIn`).
  public func signInWithGoogle(_ grant: GoogleSignIn.Grant) async throws -> SignIn {
    struct Body: Encodable { let code: String; let codeVerifier: String; let nonce: String }
    let body = Body(code: grant.code, codeVerifier: grant.verifier, nonce: grant.nonce)
    return try Self.decode(SignIn.self, try await send(json("POST", "/v1/auth/google/code", body: body)))
  }

  /// `POST /v1/auth/logout`: ends this session on the server.
  public func logOut(token: String) async throws {
    _ = try await send(request("POST", "/v1/auth/logout", token: token))
  }

  // MARK: Account

  /// `GET /v1/me`: the check-in (account, cloud session head, today's Dew Agent use).
  public func me(token: String) async throws -> DewCheckIn {
    try Self.decode(DewCheckIn.self, try await send(request("GET", "/v1/me", token: token)))
  }

  /// `GET /v1/app` → the oldest build the server answers (`minBuild`), or nil when it answers every build. Public: no token.
  public func minimumBuild() async throws -> Int? {
    struct Response: Decodable { let minBuild: Int? }
    return try Self.decode(Response.self, try await send(request("GET", "/v1/app"))).minBuild
  }

  /// `PATCH /v1/me {name?, pictureUrl?}`.
  public func updateProfile(name: String? = nil, pictureURL: URL? = nil, setupFinished: Bool? = nil, token: String) async throws -> DewUser {
    struct Body: Encodable { let name: String?; let pictureUrl: String?; let setupFinished: Bool? }
    struct Response: Decodable { let user: DewUser }
    let body = Body(name: name, pictureUrl: pictureURL?.absoluteString, setupFinished: setupFinished)
    let data = try await send(json("PATCH", "/v1/me", token: token, body: body))
    return try Self.decode(Response.self, data).user
  }

  /// `DELETE /v1/me` → 204: the account, its sign-ins, sessions, synced records and reports.
  public func deleteAccount(token: String) async throws {
    _ = try await send(request("DELETE", "/v1/me", token: token))
  }

  // MARK: Cloud sync

  /// `DELETE /v1/sync` (Reset account: every synced record goes).
  /// `sealing`: the caller seals (the Mac), so it may reset a sealed account; without it a sealed account answers 426.
  public func clearSync(sealing: Bool = false, key: ResetKey? = nil, token: String) async throws {
    var r = request("DELETE", "/v1/sync", token: token)
    if sealing { r.setValue("1", forHTTPHeaderField: DewAPIClient.sealingHeader) }
    if let key {
      r.setValue("application/json", forHTTPHeaderField: "Content-Type")
      r.httpBody = try JSONSerialization.data(withJSONObject: key.body)
    }
    _ = try await send(r)
  }

  /// The key a sealed account's Reset account names, which the server writes into the new epoch with it, so the account
  /// never waits for this Mac to send it: the account's key it keeps (its recovery wrap carried over too), or a new key's
  /// id. Never a key itself.
  public enum ResetKey: Sendable, Equatable {
    case keep(keyID: String)
    case new(keyID: String, made: Double)

    var body: [String: Any] {
      switch self {
      case .keep(let id): return ["keep": id]
      case .new(let id, let made): return ["key": ["keyId": id, "made": made]]
      }
    }
  }

  // MARK: Plumbing

  /// What every request says it is (`X-Dew-Client`): `mac/<CFBundleVersion>` from a published Mac build, `mac/dev` from
  /// a local build or test run, `ios/<CFBundleVersion>` from the iOS app. The server refuses a Mac below its minimum build with
  /// 426 `app_update_required` (`.appUpdateRequired`; server `lib/minBuild.ts`).
  public static let clientHeader = "X-Dew-Client"
  public static let client = clientName(info: Bundle.main.infoDictionary)

  static func clientName(info: [String: Any]?) -> String {
    let text = { (key: String) -> String? in
      guard let value = (info?[key] as? String)?.trimmingCharacters(in: .whitespaces), !value.isEmpty, !value.hasPrefix("$(") else { return nil }
      return value
    }
    let build = text("CFBundleVersion").flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
#if os(iOS)
    return "ios/" + (build.map(String.init) ?? "dev")
#else
    // Published builds carry an update feed (`AppVersion.isPublished`); their build is the publisher's counter.
    guard text("SUFeedURL") != nil, let build else { return "mac/dev" }
    return "mac/\(build)"
#endif
  }

  public func request(_ method: String, _ path: String, token: String? = nil, body: Data? = nil) -> URLRequest {
    var r = URLRequest(url: config.api(path))
    r.httpMethod = method
    r.setValue(Self.client, forHTTPHeaderField: Self.clientHeader)
    if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    r.httpBody = body
    return r
  }

  func json(_ method: String, _ path: String, token: String? = nil, body: some Encodable) throws -> URLRequest {
    let data: Data
    do { data = try JSONEncoder().encode(body) } catch { throw DewAPIError.invalidInput("Couldn't encode the request.") }
    return request(method, path, token: token, body: data)
  }

  /// Sends; any status outside 2xx is an error carrying the server's message.
  public func send(_ request: URLRequest) async throws -> Data {
    let (data, response) = try await callTransport { try await transport.send(request) }
    try Self.check(data, response)
    return data
  }

  static func check(_ data: Data, _ response: HTTPURLResponse) throws {
    guard (200..<300).contains(response.statusCode) else {
      throw DewAPIError.response(status: response.statusCode, data: data, retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
    }
  }

  func callTransport<T: Sendable>(_ body: () async throws -> T) async throws -> T {
    do { return try await body() } catch { throw DewAPIError.from(error) }
  }

  static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
    do { return try JSONDecoder().decode(T.self, from: data) } catch { throw DewAPIError.decoding("\(T.self): \(error)") }
  }
}

/// A request was refused because this build is below the server's minimum (426 with `X-Dew-Min-Build`): posted with
/// `minBuild` (Int) in `userInfo`, from any thread, whichever feature sent it (`MinimumBuildGate` listens).
public enum DewMinimumBuildRefusal {
  public static let notification = Notification.Name("DewMinimumBuildRefusal")
  public static let header = "X-Dew-Min-Build"

  static func note(_ response: HTTPURLResponse) {
    guard response.statusCode == 426, let text = response.value(forHTTPHeaderField: header), let minBuild = Int(text) else { return }
    NotificationCenter.default.post(name: notification, object: nil, userInfo: ["minBuild": minBuild])
  }
}

/// The client's transport: every request passes `admit` first. One to a model (`AIModelRequestRecognizer`) must name a
/// feature that's on, checked again here: the switch may have turned off since the request was made. Every answer that
/// says the build is too old is noted (`DewMinimumBuildRefusal`), streamed ones included.
struct AIGatedTransport: DewHTTPTransport {
  let base: any DewHTTPTransport
  let gate: AIGate

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    try admit(request)
    let answer = try await base.send(request)
    DewMinimumBuildRefusal.note(answer.1)
    return answer
  }

  func lines(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>) {
    try admit(request)
    let answer = try await base.lines(request)
    DewMinimumBuildRefusal.note(answer.0)
    return answer
  }

  func admit(_ request: URLRequest) throws {
    guard let feature = try AIModelRequests.recognizer?.feature(of: request) else { return }
    if let refusal = gate.refusal(feature) { throw refusal }
  }
}
