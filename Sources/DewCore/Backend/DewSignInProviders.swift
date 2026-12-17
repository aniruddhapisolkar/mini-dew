import CryptoKit
import Foundation

/// "Continue with Apple": Apple's web flow for the Services ID `com.dewbrowser.web` with `response_mode=form_post`
/// to the registered redirect; the app intercepts that post (it never leaves the Mac) and hands the ID token to Dew's
/// server, which checks it with Apple's keys, its audience and the nonce.
public enum AppleSignInResponse {
  public struct Identity: Equatable, Sendable {
    public var idToken: String
    /// Only on the first authorization (Apple's `user` field).
    public var name: String?
    /// The raw nonce whose hash went into the authorize URL (the server checks the token carries it).
    public var nonce: String?
  }

  /// A fresh nonce (Apple's and Google's): its SHA-256 (hex) goes into the authorize URL and comes back in the token, the
  /// raw value goes to the server with the token. A token picked up on its own can't be replayed without it.
  public static func makeNonce() -> (raw: String, hash: String) {
    let raw = GoogleSignIn.makeVerifier()
    return (raw, SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined())
  }

  /// Parses the intercepted `application/x-www-form-urlencoded` body (`code`, `id_token`, optional `user`).
  public static func parse(formBody: Data) -> Identity? {
    guard let body = String(data: formBody, encoding: .utf8) else { return nil }
    var fields: [String: String] = [:]
    for pair in body.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
      guard let key = parts.first else { continue }
      let raw = parts.count > 1 ? parts[1] : ""
      fields[key] = raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
    }
    guard let idToken = fields["id_token"], idToken.split(separator: ".").count == 3 else { return nil }
    return Identity(idToken: idToken, name: fields["user"].flatMap(name(fromUserJSON:)))
  }

  /// The JWT payload's claims, unverified (the server verifies; the app only reads them for display and tests).
  public static func claims(ofJWT token: String) -> [String: Any]? {
    let segments = token.split(separator: ".")
    guard segments.count >= 2 else { return nil }
    var payload = String(segments[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while payload.count % 4 != 0 { payload += "=" }
    guard let data = Data(base64Encoded: payload) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  /// `{"name": {"firstName": …, "lastName": …}}` → "First Last".
  static func name(fromUserJSON json: String) -> String? {
    guard let data = json.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let name = object["name"] as? [String: Any] else { return nil }
    let full = [name["firstName"] as? String, name["lastName"] as? String].compactMap { $0 }.joined(separator: " ")
      .trimmingCharacters(in: .whitespaces)
    return full.isEmpty ? nil : full
  }
}

/// "Continue with Google" goes through Dew's server, which holds Google's client and its secret (so
/// the client can change without an app update): the browser opens `<api>/auth/google/start` with this sign-in's
/// `state`, the nonce's SHA-256 and the PKCE challenge; Google comes back through the server to the app's listener
/// with a code (`GoogleBrowserSignIn`); the app hands the code, its verifier and the raw nonce to
/// `POST /v1/auth/google/code`, and the server exchanges the code and signs in. The verifier and the raw nonce never
/// leave the app before that, so a code picked up from the browser is worth nothing on its own.
public enum GoogleSignIn {
  /// What the app sends the server once Google has answered.
  public struct Grant: Equatable, Sendable {
    public var code: String
    /// PKCE's verifier, whose S256 challenge went to Google.
    public var verifier: String
    /// The raw nonce, whose SHA-256 went to Google and comes back in its ID token.
    public var nonce: String

    public init(code: String, verifier: String, nonce: String) {
      self.code = code
      self.verifier = verifier
      self.nonce = nonce
    }
  }

  /// 32 random bytes, base64url (43 characters): PKCE's verifier, and the secrets in nonces and `state`.
  public static func makeVerifier() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return base64URL(Data(bytes))
  }

  public static func challenge(for verifier: String) -> String {
    base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
