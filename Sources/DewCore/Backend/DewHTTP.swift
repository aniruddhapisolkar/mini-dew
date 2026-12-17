import Foundation

/// HTTP transport for Dew's server: `URLSession` in the app, a fake in tests.
public protocol DewHTTPTransport: Sendable {
  /// The whole response (any status; the client decides what counts as success).
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
  /// The response body as a stream of lines (server-sent events). Blank lines may be dropped.
  func lines(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>)
}

public struct URLSessionDewTransport: DewHTTPTransport {
  let session: URLSession
  /// Where the server's answers tell the time (Dew's server only, `DewBackend`'s): the certificate card's clock check.
  let clock: ServerClock?

  public init(session: URLSession = URLSessionDewTransport.makeSession(), clock: ServerClock? = nil) {
    self.session = session
    self.clock = clock
  }

  /// Own session (not `URLSession.shared`): default cookie storage, 60 s idle timeout.
  public static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 60 * 30
    return URLSession(configuration: configuration)
  }

  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let sent = clock?.mark()
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw DewAPIError.transport("No HTTP response") }
    if let clock, let sent { clock.record(http, sent: sent) }
    return (data, http)
  }

  public func lines(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, any Error>) {
    let sent = clock?.mark()
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw DewAPIError.transport("No HTTP response") }
    if let clock, let sent { clock.record(http, sent: sent) }
    let stream = AsyncThrowingStream<String, any Error> { continuation in
      let task = Task {
        do {
          for try await line in bytes.lines { continuation.yield(line) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
    return (http, stream)
  }
}

/// A backend failure, with text fit for the UI: it says what happened.
/// Billing's own words for a stop the server sent (out of credits, a model on a paid plan), from the private side
/// (`@objc(DewBillingWordsPrivate)` in `Private/`, found by name at run time; docs/public-repo.md). Apart from
/// `DewExtras` so the iOS app, which shares this file, finds it too. Nil in a public build.
public protocol DewBillingWords: AnyObject {
  static func describe(_ error: DewAPIError) -> String?
}

private let dewBillingWords = NSClassFromString("DewBillingWordsPrivate") as? any DewBillingWords.Type

public enum DewAPIError: Error, Equatable, LocalizedError, Sendable {
  case notSignedIn
  /// Non-2xx answer. `message` is the server's `{"error": {"message"}}` (written for people) or a short body excerpt.
  case http(status: Int, message: String?)
  case decoding(String)
  case transport(String)
  case invalidInput(String)
  /// Settings › AI has the feature off, or "AI" itself (nil): nothing was sent.
  case aiOff(AIFeature?)
  /// The server's `ai_history`: the model's provider refused the chat's own history (thinking it made, replayed where it
  /// no longer holds). Asking again sends the same history, so only a new chat goes on.
  case aiHistory
  /// The server's `ai_busy`: the model's provider was busy or failing, after the server's own quick retries, or the
  /// account's running requests hold the rest of its day; asked again later (`retryAfter`, seconds, the server's
  /// `Retry-After`) it may answer. Never a day's limit (`daily_limit`).
  case aiBusy(retryAfter: TimeInterval?)
  /// The server's 402 `out_of_credits` (billing on for the account): Dew's models are stopped until
  /// the credits come back (`resetsAt`), more are bought, or the plan changes. Never for a coding agent's own sign-in.
  case outOfCredits(DewOutOfCredits)
  /// The server's 402 `plan_required`: the model asked for is on paid plans only (billing on, a Free account).
  case planRequired(DewPlanRequired)
  /// The server's 429 `daily_limit`: the day's AI budget is spent (Free's daily ceiling with billing on). Asked again before
  /// `retryAfter` (seconds, the server's `Retry-After`) it says the same.
  case dailyLimit(retryAfter: TimeInterval?, message: String?)
  /// The server's 426 `app_update_required`: this build is below the oldest it answers (`minBuild`, server
  /// `lib/minBuild.ts`). The app asks to update (`MinimumBuildGate`); the feature that sent it says the server's words.
  case appUpdateRequired(minBuild: Int?, message: String?)

  public var errorDescription: String? {
    switch self {
    case .notSignedIn: return "You're not signed in to Dew."
    case .http(let status, let message):
      if let message, !message.isEmpty { return message }
      return "Dew answered with an error (\(status))."
    case .decoding: return "Dew sent an answer this version doesn't understand."
    case .transport(let reason): return "Couldn't reach Dew (\(reason))."
    case .invalidInput(let reason): return reason
    case .aiOff(let feature?): return "\(feature.title) is off in Settings › AI."
    case .aiOff(nil): return "AI is off in Settings › AI."
    case .aiHistory: return "This chat can't go on. Start a new chat to keep going."
    case .aiBusy: return "Dew Agent is busy right now. Try again in a moment."
    case .outOfCredits(let info): return dewBillingWords?.describe(self) ?? info.message ?? "You're out of credits."
    case .planRequired(let info): return dewBillingWords?.describe(self) ?? info.message ?? "This model is on a paid plan."
    case .dailyLimit(_, let message?) where !message.isEmpty: return message
    case .dailyLimit: return "You've used a lot of AI today. It'll be back tomorrow."
    case .appUpdateRequired(_, let message?) where !message.isEmpty: return message
    case .appUpdateRequired: return "This version of Dew is too old. Update Dew to keep using it."
    }
  }

  /// 401/403: the token was refused.
  public var isUnauthorized: Bool {
    if case .http(let status, _) = self { return status == 401 || status == 403 }
    return self == .notSignedIn
  }

  public static func from(_ error: any Error) -> DewAPIError {
    if let error = error as? DewAPIError { return error }
    if let error = error as? URLError { return .transport(error.localizedDescription) }
    return .transport(String(describing: error))
  }

  /// A non-2xx answer: `.aiHistory` for the server's `ai_history`, `.aiBusy` for its `ai_busy` (with its `Retry-After`),
  /// `.outOfCredits` for a 402 `out_of_credits`, `.dailyLimit` for a 429 `daily_limit`, `.appUpdateRequired` for a 426
  /// `app_update_required`, else `.http` with the server's message.
  static func response(status: Int, data: Data, retryAfter: String? = nil) -> DewAPIError {
    let error = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
    let code = error?["code"] as? String
    let after = retryAfter.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
    if status == 400, code == "ai_history" { return .aiHistory }
    if code == "ai_busy" { return .aiBusy(retryAfter: after) }
    if status == 402, code == "out_of_credits" {
      return .outOfCredits(DewOutOfCredits(plan: (error?["plan"] as? String).flatMap(DewPlanID.init(rawValue:)),
                                           resetsAt: DewBillingDate.parse(error?["resetsAt"]), message: error?["message"] as? String))
    }
    if status == 402, code == "plan_required" {
      return .planRequired(DewPlanRequired(model: error?["model"] as? String, plan: (error?["plan"] as? String).flatMap(DewPlanID.init(rawValue:)),
                                           message: error?["message"] as? String))
    }
    if status == 429, code == "daily_limit" { return .dailyLimit(retryAfter: after, message: serverMessage(data)) }
    if status == 426, code == "app_update_required" {
      return .appUpdateRequired(minBuild: (error?["minBuild"] as? NSNumber)?.intValue, message: serverMessage(data))
    }
    return .http(status: status, message: serverMessage(data))
  }

  /// The server said the account's credits are spent (`outOfCredits`).
  public var outOfCredits: DewOutOfCredits? {
    if case .outOfCredits(let info) = self { return info }
    return nil
  }

  /// `{"error": {"message"}}` (Dew), `{"error": "…"}`, or the first 200 characters of the body.
  static func serverMessage(_ data: Data) -> String? {
    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let text = object["error"] as? String { return text }
      if let text = object["message"] as? String { return text }
      if let nested = object["error"] as? [String: Any], let text = nested["message"] as? String { return text }
    }
    guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
          !text.hasPrefix("<") else { return nil }
    return String(text.prefix(200))
  }
}
