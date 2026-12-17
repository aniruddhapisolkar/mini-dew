import CryptoKit
import Foundation
#if os(macOS)
import SystemConfiguration
#endif

/// Where and as whom the app talks to Dew's server. Which server a build talks to is its configuration's
/// (`Server.bundled`, from Config/Backend.xcconfig); a build made without one has no account, sync or cloud sessions.
///
/// Cloud sessions name the device that saved them ("Continue where you left off?" offers only another device's session).
public struct DewBackendConfig: Sendable, Equatable {
  public var apiBase: URL
  /// This build's version (`CFBundleShortVersionString`): the version gate and a cloud session's `appVersion`.
  public var appVersion: String
  /// A stable id for this Mac and profile (kept in the profile's defaults).
  public var deviceID: String
  /// "<Computer Name> · Dew", shown where a session or cloud session names its device.
  public var deviceName: String
  /// Apple web sign-in (`client_id` is `appleClientID`).
  public var appleAuthorizeURL: URL
  /// Where Apple's web flow posts its answer. The app catches that post before it leaves the Mac; the URL only has to
  /// be one registered for the Services ID (the server's `/apple-sign-in`).
  public var appleRedirectURL: URL
  /// Where Apple's answer goes for a sign-in in Safari (`POST /auth/apple/return`). Nil keeps Apple's page in the app.
  public var appleBrowserReturnURL: URL?
  /// The Services ID Apple's web sign-in names (`Server.appleServicesID`); empty: no Sign in with Apple.
  public var appleClientID: String

  /// `appleRedirectURL` defaults to the server's `/apple-sign-in`.
  public init(apiBase: URL, appVersion: String = Self.bundleVersion(), deviceID: String = "unknown", deviceName: String = Self.defaultDeviceName(),
              appleAuthorizeURL: URL = Self.appleAuthorize, appleRedirectURL: URL? = nil,
              appleBrowserReturnURL: URL? = nil, appleClientID: String = "") {
    self.apiBase = apiBase
    self.appVersion = appVersion
    self.deviceID = deviceID
    self.deviceName = deviceName
    self.appleAuthorizeURL = appleAuthorizeURL
    self.appleRedirectURL = appleRedirectURL ?? Self.join(apiBase, "/apple-sign-in")
    self.appleBrowserReturnURL = appleBrowserReturnURL
    self.appleClientID = appleClientID
  }

  /// Apple's own page for its web sign-in.
  public static let appleAuthorize = URL(string: "https://appleid.apple.com/auth/authorize")!

  /// The server a build is made for, as its configuration names it: `DEW_SERVER_URL` and the Apple values in
  /// Config/Backend.xcconfig, which the Info.plist carries (`DewServerURL`, …). The public repository leaves them empty.
  public struct Server: Sendable, Equatable {
    public var api: URL
    /// Apple's Services ID for web sign-in on this server's team; empty: no Sign in with Apple.
    public var appleServicesID: String
    /// Registered on the Services ID: Apple refuses an address it doesn't know. Nil: the server's `/apple-sign-in`.
    public var appleRedirectURL: URL?
    /// Nil: the server's `/auth/apple/return`.
    public var appleBrowserReturnURL: URL?

    public init(api: URL, appleServicesID: String = "", appleRedirectURL: URL? = nil, appleBrowserReturnURL: URL? = nil) {
      self.api = api
      self.appleServicesID = appleServicesID
      self.appleRedirectURL = appleRedirectURL
      self.appleBrowserReturnURL = appleBrowserReturnURL
    }

    /// The server `bundle`'s configuration names, or nil when it names none.
    public static func bundled(_ bundle: Bundle = .main) -> Server? {
      func value(_ key: String) -> String? {
        (bundle.object(forInfoDictionaryKey: key) as? String)
          .map { $0.trimmingCharacters(in: .whitespaces) }
          .flatMap { $0.isEmpty || $0.hasPrefix("$(") ? nil : $0 }
      }
      guard let api = value("DewServerURL").flatMap(URL.init(string:)), api.scheme != nil else { return nil }
      return Server(api: api, appleServicesID: value("DewAppleServicesID") ?? "",
                    appleRedirectURL: value("DewAppleRedirectURL").flatMap(URL.init(string:)),
                    appleBrowserReturnURL: value("DewAppleBrowserReturnURL").flatMap(URL.init(string:)))
    }

    /// This app's server (`bundled()` of the main bundle), read once.
    public static let current: Server? = bundled()
  }

  /// `server`'s config for this device.
  public init(server: Server, deviceID: String, deviceName: String = Self.defaultDeviceName(), appVersion: String = Self.bundleVersion()) {
    self.init(apiBase: server.api, appVersion: appVersion, deviceID: deviceID, deviceName: deviceName,
              appleRedirectURL: server.appleRedirectURL, appleBrowserReturnURL: server.appleBrowserReturnURL ?? Self.join(server.api, "/auth/apple/return"),
              appleClientID: server.appleServicesID)
  }

  /// This build's own server's config (`Server.current`), or nil in a build made without one.
  public static func bundled(deviceID: String) -> DewBackendConfig? {
    Server.current.map { DewBackendConfig(server: $0, deviceID: deviceID) }
  }

  /// Another Dew server (`--dew-api=<url>`): a dev deployment, or the E2E mock (whose Apple stand-in lives under its
  /// API, `__apple/…`; Google needs nothing here, the server holds its client). A dev deployment signs in with Apple
  /// through this build's own server's registration (`server`), which Apple knows.
  public static func custom(api: URL, deviceID: String, deviceName: String = Self.defaultDeviceName(),
                            server: Server? = Server.current) -> DewBackendConfig {
    if isMock(api) {
      return DewBackendConfig(apiBase: api, deviceID: deviceID, deviceName: deviceName,
                              appleAuthorizeURL: api.appendingPathComponent("__apple/auth/authorize"),
                              appleRedirectURL: api.appendingPathComponent("apple-sign-in"),
                              appleClientID: server?.appleServicesID ?? "mock")
    }
    var config = server.map { DewBackendConfig(server: $0, deviceID: deviceID, deviceName: deviceName) }
      ?? DewBackendConfig(apiBase: api, deviceID: deviceID, deviceName: deviceName)
    config.apiBase = api
    return config
  }

  /// Where the E2E mock serves its API (`scripts/mock-dew`; its "S3" is `/mock-files`).
  public static let mockAPIPath = "/mock-api"

  /// `api` is the E2E mock's: under `/mock-api`.
  public static func isMock(_ api: URL) -> Bool { api.path.hasSuffix(mockAPIPath) }

  /// The E2E mock (`scripts/mock-dew`, mounted under `/mock-api`).
  public static func mock(api: URL, deviceName: String = "E2E Mac · Dew") -> DewBackendConfig {
    custom(api: api, deviceID: "e2e-device", deviceName: deviceName)
  }

  /// This build's own server (`Server.current`), not another one given at launch.
  public var isProduction: Bool { apiBase == Server.current?.api }

  /// Apple's authorize URL for this sign-in; `nonceHash` is the SHA-256 (hex) of the nonce the server is then given.
  public func appleAuthorizeRequestURL(nonceHash: String) -> URL {
    appleAuthorizeRequestURL(nonceHash: nonceHash, redirect: appleRedirectURL, state: nil)
  }

  /// The same for a sign-in in Safari; `state` is `<listener's port>.<secret>` (`AppleBrowserSignIn`).
  public func appleBrowserAuthorizeRequestURL(nonceHash: String, state: String) -> URL? {
    appleBrowserReturnURL.map { appleAuthorizeRequestURL(nonceHash: nonceHash, redirect: $0, state: state) }
  }

  /// "Continue with Google"'s first page, on Dew's server (`GET /auth/google/start`), which sends the browser on to
  /// Google with the server's own client. The app holds no Google client: `state` is `<listener's port>.<secret>`
  /// (`GoogleBrowserSignIn`), `nonceHash` the SHA-256 (hex) of the nonce, `codeChallenge` PKCE's S256 challenge.
  public func googleSignInStartURL(state: String, nonceHash: String, codeChallenge: String) -> URL {
    var components = URLComponents(url: api("/auth/google/start"), resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "nonce", value: nonceHash),
      URLQueryItem(name: "code_challenge", value: codeChallenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
    ]
    return components.url!
  }

  private func appleAuthorizeRequestURL(nonceHash: String, redirect: URL, state: String?) -> URL {
    var components = URLComponents(url: appleAuthorizeURL, resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "response_type", value: "code id_token"),
      URLQueryItem(name: "response_mode", value: "form_post"),
      URLQueryItem(name: "client_id", value: appleClientID),
      URLQueryItem(name: "redirect_uri", value: redirect.absoluteString),
      URLQueryItem(name: "scope", value: "name email"),
      URLQueryItem(name: "nonce", value: nonceHash),
    ] + (state.map { [URLQueryItem(name: "state", value: $0)] } ?? [])
    return components.url!
  }

  public func api(_ path: String) -> URL { Self.join(apiBase, path) }

  static func join(_ base: URL, _ path: String) -> URL {
    let b = base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString
    return URL(string: b + (path.hasPrefix("/") ? path : "/" + path))!
  }

  /// The device id for a profile's random id on a given Mac (32 hex characters; the same inputs give the same id).
  public static func deviceID(profileID: String, machineID: String?) -> String {
    let digest = SHA256.hash(data: Data("\(machineID ?? "unknown-mac"):\(profileID)".utf8))
    return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  public static func bundleVersion(bundle: Bundle = .main) -> String {
    (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.0"
  }

  /// "<Computer Name> · <app name>".
  public static func defaultDeviceName(bundle: Bundle = .main) -> String {
    // SCDynamicStoreCopyComputerName reads the local configd store directly, avoiding Host.current().localizedName's
    // synchronous Bonjour/mDNS lookup on the launch critical path. It's macOS-only: the iOS app compiles this file by
    // path and gets a `Host` shim from the iOS app's project, which answers "iPhone" without a lookup.
    #if os(macOS)
    let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
    #else
    let name = Host.current().localizedName
    #endif
    let computer = name
      .flatMap { let s = $0.trimmingCharacters(in: .whitespacesAndNewlines); return s.isEmpty ? nil : s } ?? "Mac"
    let app = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Dew"
    return "\(computer) · \(app)"
  }
}
