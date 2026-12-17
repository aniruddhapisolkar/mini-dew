import Foundation

/// "Continue with Apple" in Safari, where Apple offers Touch ID. Apple posts its answer to Dew's server
/// (`POST /auth/apple/return`), which sends the browser on to a listener on this Mac (`LoopbackSignIn`). The nonce
/// stays here until the token goes to the server.
@MainActor
public final class AppleBrowserSignIn {
  public typealias Completion = @MainActor (Result<AppleSignInResponse.Identity, any Error>) -> Void

  private let config: DewBackendConfig
  private let nonce = AppleSignInResponse.makeNonce()
  private let loopback = LoopbackSignIn<AppleSignInResponse.Identity>(
    parse: AppleSignInResponse.parseBrowserReturn(requestLine:secret:),
    couldNotStart: "Couldn't start Apple sign-in. Try again, or continue with email.",
    timedOut: "Apple sign-in didn't finish in Safari. Try again, or continue with email.")

  public init(config: DewBackendConfig) {
    self.config = config
  }

  /// Listens, then hands `open` Apple's page for this sign-in. An answer or `cancel()` calls `completion` once;
  /// `returned` is called first when the answer came from Safari (not on `cancel()` or the timeout).
  public func start(timeout seconds: TimeInterval = 300, open: @escaping @MainActor (URL) -> Void, returned: @escaping @MainActor () -> Void = {},
                    completion: @escaping Completion) {
    let config = config, nonce = nonce
    loopback.start(timeout: seconds, page: { config.appleBrowserAuthorizeRequestURL(nonceHash: nonce.hash, state: $0) },
                   open: open, returned: returned) { answer in
      completion(answer.map { identity in
        var identity = identity
        identity.nonce = nonce.raw
        return identity
      })
    }
  }

  public func cancel() { fail("Apple sign-in was canceled.") }

  /// Safari couldn't be opened, for one.
  public func fail(_ message: String) { loopback.fail(message) }
}

extension AppleSignInResponse {
  /// The browser's request to the listener: `GET /apple-return?state=<port>.<secret>&id_token=…&user=…`, or `&error=…`.
  /// Nil when it isn't the answer to the sign-in holding `secret`.
  static func parseBrowserReturn(requestLine: String, secret: String) -> Result<Identity, any Error>? {
    guard let fields = LoopbackSignIn<Identity>.fields(requestLine: requestLine, path: "/apple-return", secret: secret) else { return nil }
    guard let idToken = fields["id_token"], idToken.split(separator: ".").count == 3 else {
      // lint: spelling-ok the sign-in page's error code
      let cancelled = fields["error"] == "cancelled"
      return .failure(DewAPIError.invalidInput(cancelled ? "Apple sign-in was canceled." : "Apple sign-in didn't finish. Try again, or continue with email."))
    }
    return .success(Identity(idToken: idToken, name: fields["user"].flatMap(name(fromUserJSON:))))
  }
}
