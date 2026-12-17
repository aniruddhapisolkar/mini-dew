import Foundation

/// "Continue with Google" (`GoogleSignIn`): the browser opens Dew's server's start page, Google answers through the
/// server (`GET /auth/google/return`), which sends the browser on to a listener on this Mac (`LoopbackSignIn`) with the
/// code. The PKCE verifier and the nonce stay here until the code goes to the server (`POST /v1/auth/google/code`).
@MainActor
public final class GoogleBrowserSignIn {
  public typealias Completion = @MainActor (Result<GoogleSignIn.Grant, any Error>) -> Void

  private let config: DewBackendConfig
  private let verifier = GoogleSignIn.makeVerifier()
  private let nonce = AppleSignInResponse.makeNonce()
  private let loopback = LoopbackSignIn<String>(
    parse: GoogleSignIn.parseBrowserReturn(requestLine:secret:),
    couldNotStart: "Couldn't start Google sign-in. Try again, or continue with email.",
    timedOut: "Google sign-in didn't finish in your browser. Try again, or continue with email.")

  public init(config: DewBackendConfig) {
    self.config = config
  }

  /// Listens, then hands `open` the server's start page for this sign-in. An answer, `cancel()` or `fail` calls
  /// `completion` once; `returned` is called first when the answer came to the listener from a browser.
  public func start(timeout seconds: TimeInterval = 600, open: @escaping @MainActor (URL) -> Void, returned: @escaping @MainActor () -> Void = {},
                    completion: @escaping Completion) {
    let config = config, verifier = verifier, nonce = nonce
    loopback.start(timeout: seconds, page: {
      config.googleSignInStartURL(state: $0, nonceHash: nonce.hash, codeChallenge: GoogleSignIn.challenge(for: verifier))
    }, open: open, returned: returned) { answer in
      completion(answer.map { GoogleSignIn.Grant(code: $0, verifier: verifier, nonce: nonce.raw) })
    }
  }

  /// Whether the page opens in a window of Dew's own: only when the default browser is this app. macOS keeps the
  /// default browser as a bundle id, so the id is what's compared. Any other Dew (the installed one, for a dev copy) is
  /// a browser like Safari: the page opens there, signed in to Google as that Dew is, and answers through the listener.
  public static func opensInOwnWindow(defaultBrowser: String?, this: String?) -> Bool {
    defaultBrowser != nil && defaultBrowser == this
  }

  /// Whether `url` goes to this sign-in's listener: Dew's own sign-in window stops there and hands it to `take`.
  public func isReturn(_ url: URL) -> Bool { loopback.isListenerAddress(url) }

  /// The answer in an address Dew's own window caught on its way to the listener. False when it isn't this
  /// sign-in's; the sign-in then keeps waiting.
  @discardableResult
  public func take(_ url: URL) -> Bool { loopback.take(url) }

  public func cancel() { fail("Google sign-in was canceled.") }

  public func fail(_ message: String) { loopback.fail(message) }
}

extension GoogleSignIn {
  /// The browser's request to the listener: `GET /google-return?state=<port>.<secret>&code=…`, or `&error=cancelled`
  /// (or `failed`). Nil when it isn't the answer to the sign-in holding `secret`.
  static func parseBrowserReturn(requestLine: String, secret: String) -> Result<String, any Error>? {
    guard let fields = LoopbackSignIn<String>.fields(requestLine: requestLine, path: "/google-return", secret: secret) else { return nil }
    guard let code = fields["code"], !code.isEmpty, fields["error"] == nil else {
      // lint: spelling-ok the sign-in page's error code
      let cancelled = fields["error"] == "cancelled"
      return .failure(DewAPIError.invalidInput(cancelled ? "Google sign-in was canceled." : "Google sign-in didn't finish. Try again, or continue with email."))
    }
    return .success(code)
  }
}
