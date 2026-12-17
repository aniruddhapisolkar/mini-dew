import Foundation

/// An identity provider's sign-in page (an OAuth 2 / OpenID Connect authorize request, SAML, WS-Federation, a hosted
/// sign-in page), known by its address alone, before it loads: such a page shows in the sign-in pop-up, never in Peek.
/// Read from the providers' own docs on 2026-11-09 (WorkOS, Better Auth, Auth.js, Clerk, Auth0, Okta, Entra, Cognito,
/// Firebase, Supabase, Stytch, Descope, Kinde, FusionAuth, Keycloak, Ory, Zitadel, Logto, authentik, Authelia,
/// PropelAuth, Frontegg, Duende, AD FS, Ping, OneLogin, JumpCloud, Shibboleth and the big social sign-ins). The
/// standards come first, so a provider on a company's own domain (`login.acme.com`) needs no list:
/// 1. **The request**: an OAuth client (`client_id`) with what only an authorize request carries (`redirect_uri`,
///    `response_type`, a pushed request's `request_uri`, `code_challenge`, an `openid` scope), a SAML request, a
///    WS-Federation sign-in (`wa=wsignin1.0`), an OAuth 1 request token on its authorize page, an Ory login challenge,
///    an OpenID 2 sign-in (`openid.mode=checkid_setup`, Steam's).
/// 2. **Paths only identity providers serve** (Keycloak's `/protocol/openid-connect/auth`, Okta's
///    `/oauth2/v1/authorize`, Entra's `/oauth2/v2.0/authorize`, AD FS's `/adfs/ls`, Firebase's `/__/auth/handler`,
///    Supabase's `/auth/v1/authorize`, GitHub's `/login/oauth/authorize`, …); a common ending (`/authorize`,
///    `/oauth2/auth`) only with a request's `client_id` or `response_type` (a docs page about `/authorize` isn't one).
/// 3. **Hosts of hosted sign-in pages**, which can open with nothing in the address (WorkOS AuthKit's `*.authkit.app`,
///    Clerk's `*.accounts.dev`, Kinde, Zitadel, Logto, Frontegg, a company's Okta / Auth0 / OneLogin).
/// Better Auth and Auth.js start a sign-in with a form sent to the app (never a page's address): the first page a window
/// opens at is the provider's, caught above. A page opened at the app's own `/login` that sends it on to a provider is
/// caught there (`TabRuntime`'s Peek that turns into the sign-in pop-up). Not one: a code to type for a device
/// (`github.com/login/device`), a page that only mentions OAuth.
public enum IdentityProviders {
  /// `url` is an identity provider's sign-in page (rules above).
  public static func isSignInRequest(_ url: URL?) -> Bool {
    guard let url, let host = SiteMatching.host(of: url) else { return false }
    let parts = pathParts(url)
    if isDeviceCodePage(host: host, parts: parts) { return false }
    if isProviderHost(host) { return true }
    let query = queryItems(url)
    let names = Set(query.map(\.name))
    if hasRequestShape(query, names: names, parts: parts) { return true }
    if providerPaths.contains(where: { hasRun(parts, $0) }) { return true }
    // A common ending is a provider's only with a request's parameter.
    return !names.isDisjoint(with: ["client_id", "response_type"]) && commonEndings.contains { ends(parts, with: $0) }
  }

  /// `host` serves only sign-in pages (an identity service's own host, or a hosted sign-in page's).
  public static func isProviderHost(_ host: String) -> Bool {
    if providerHosts.contains(host) { return true }
    // A service's own site under its name (`docs.kinde.com`, `developer.okta.com`) is no sign-in page.
    guard let first = host.split(separator: ".").first, !serviceSiteLabels.contains(String(first)) else { return false }
    return providerHostSuffixes.contains { host.hasSuffix($0) }
  }

  // MARK: 1. The request

  private static func hasRequestShape(_ query: [(name: String, value: String)], names: Set<String>, parts: [String]) -> Bool {
    func value(_ name: String) -> String? { query.first { $0.name == name }?.value.lowercased() }
    if names.contains("client_id") {
      if !names.isDisjoint(with: ["redirect_uri", "response_type", "request_uri", "request", "code_challenge"]) { return true }
      if let scope = value("scope"), scope.split(whereSeparator: { $0 == " " || $0 == "+" || $0 == "," }).contains("openid") { return true }
    }
    // A client named in the path (`/oauth2/{client}/authorize`): an OAuth response type sent to a redirect address.
    if names.contains("redirect_uri"), let type = value("response_type"),
       type.split(separator: " ").allSatisfy({ ["code", "token", "id_token", "none"].contains($0) }) { return true }
    if names.contains("samlrequest") || value("wa") == "wsignin1.0" || names.contains("login_challenge") { return true }
    // OpenID 2 ("Sign in through Steam").
    if value("openid.mode") == "checkid_setup" { return true }
    // OAuth 1 (X's `/oauth/authenticate?oauth_token=…`).
    if names.contains("oauth_token"), ends(parts, with: ["oauth", "authenticate"]) || ends(parts, with: ["oauth", "authorize"]) { return true }
    return false
  }

  // MARK: 2. Paths only identity providers serve

  /// Path parts in a row (`*`: any one part), anywhere in the path (a provider's base path before them: Keycloak's
  /// `/auth`, Duende's).
  static let providerPaths: [[String]] = [
    // OpenID Connect / OAuth 2 authorize pages.
    ["protocol", "openid-connect", "auth"],          // Keycloak
    ["oauth2", "v1", "authorize"], ["oauth2", "*", "v1", "authorize"],   // Okta
    ["oauth2", "v2.0", "authorize"],                 // Microsoft Entra, Azure AD B2C, External ID
    ["as", "authorization.oauth2"],                  // PingFederate
    ["oidc", "2", "auth"],                           // OneLogin
    ["application", "o", "authorize"],               // authentik
    ["api", "oidc", "authorization"],                // Authelia
    ["propelauth", "oauth", "authorize"],            // PropelAuth
    ["oauth2", "v1", "apps", "authorize"],           // Descope
    ["idp", "profile", "oidc", "authorize"],         // Shibboleth
    ["oauth20_authorize.srf"],                       // Microsoft account
    ["login", "oauth", "authorize"],                 // GitHub
    ["i", "oauth2", "authorize"],                    // X
    ["dialog", "oauth"],                             // Facebook
    ["services", "oauth2", "authorize"],             // Salesforce
    ["oauth", "v2", "authorization"],                // LinkedIn
    ["site", "oauth2", "authorize"],                 // Bitbucket
    ["ap", "oa"],                                    // Login with Amazon
    ["oauth2", "request_auth"],                      // Yahoo
    // SAML and WS-Federation.
    ["adfs", "ls"], ["adfs", "oauth2", "authorize"], // AD FS
    ["idp", "profile", "saml2"],                     // Shibboleth
    ["idp", "sso.saml2"], ["idp", "startsso.ping"],  // PingFederate
    ["samlp", "*"],                                  // Auth0
    ["trust", "saml2"],                              // OneLogin
    ["app", "*", "*", "sso", "saml"],                // Okta
    ["saml", "v2", "sso"],                           // Zitadel
    ["v1", "auth", "saml", "idp", "sso"],            // Descope
    ["protocol", "saml"],                            // Keycloak
    // Hosted sign-in pages and the providers' own start pages.
    ["__", "auth", "handler"],                       // Firebase (its `authDomain`, on the app's own domain too)
    ["auth", "v1", "authorize"],                     // Supabase
    ["self-service", "login", "browser"], ["self-service", "registration", "browser"],   // Ory Kratos
    ["oauth", "account", "login"], ["oauth", "account", "sign-up"],   // Frontegg
    ["ui", "v2", "login"],                           // Zitadel
    ["v1", "public", "oauth", "*", "start"], ["v1", "public", "sso", "start"],   // Stytch
    ["shibboleth.sso", "login"],                     // Shibboleth's service provider
    ["oauth2", "authorization", "*"], ["saml2", "authenticate", "*"],   // Spring Security's starts
  ]

  /// Endings many pages could have: a provider's only with a request's parameter.
  static let commonEndings: [[String]] = [
    ["authorize"], ["authorization"], ["oauth2", "auth"], ["oidc", "auth"], ["oauth"], ["auth"], ["sso", "start"],
  ]

  /// A code typed for another device (GitHub's `/login/device`, `/oauth/device`, Twitch's `/activate`): a page to use, in
  /// Peek.
  private static func isDeviceCodePage(host: String, parts: [String]) -> Bool {
    parts.last == "device" || ends(parts, with: ["device", "verify"]) || SiteMatching.site(of: host) == "twitch.tv" && parts.first == "activate"
  }

  // MARK: 3. Hosts of sign-in pages

  static let providerHosts: Set<String> = [
    "accounts.google.com", "login.microsoftonline.com", "login.microsoft.com", "login.live.com", "account.live.com",
    "login.microsoftonline.us", "login.partner.microsoftonline.cn",
    "appleid.apple.com", "idmsa.apple.com", "id.atlassian.com", "auth.atlassian.com", "login.salesforce.com",
    "auth.openai.com", "auth0.openai.com", "login.yahoo.com", "id.heroku.com", "identity.getpostman.com",
    "auth.services.adobe.com", "ims-na1.adobelogin.com", "accounts.spotify.com", "login.xero.com", "sso.godaddy.com",
    "auth.descope.io", "test.stytch.com", "api.stytch.com", "oauth.telegram.org",
    "sso.jumpcloud.com", "oauth.id.jumpcloud.com", "oauth.id.eu.jumpcloud.com", "oauth.id.in.jumpcloud.com",
    "auth.pingone.com", "auth.pingone.ca", "auth.pingone.eu", "auth.pingone.asia", "auth.pingone.com.au",
  ]

  /// A company's or an app's own host at an identity service (`acme.okta.com`, `acme.us.auth0.com`, AuthKit's
  /// `acme.authkit.app`, Clerk's `acme.accounts.dev`).
  static let providerHostSuffixes = [
    ".okta.com", ".oktapreview.com", ".okta-emea.com", ".okta-gov.com", ".okta.mil", ".auth0.com", ".onelogin.com",
    ".b2clogin.com", ".ciamlogin.com", ".amazoncognito.com", ".pingone.com", ".duosecurity.com", ".fusionauth.io",
    ".authkit.app", ".accounts.dev", ".kinde.com", ".zitadel.cloud", ".logto.app", ".frontegg.com", ".propelauthtest.com",
    ".customers.stytch.com", ".customers.stytch.dev", ".workos.com",
  ]

  /// First labels of the services' own sites under a suffix above (docs, marketing, help): not a customer's sign-in host.
  static let serviceSiteLabels: Set<String> = ["www", "docs", "developer", "developers", "help", "support", "community", "portal", "blog", "status"]

  // MARK: Matching

  static func pathParts(_ url: URL) -> [String] {
    url.path.lowercased().split(separator: "/").map(String.init)
  }

  private static func queryItems(_ url: URL) -> [(name: String, value: String)] {
    (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }
  }

  private static func matches(_ part: String, _ pattern: String) -> Bool { pattern == "*" || part == pattern }

  /// `pattern`'s parts in a row anywhere in `parts`.
  static func hasRun(_ parts: [String], _ pattern: [String]) -> Bool {
    guard parts.count >= pattern.count else { return false }
    return (0...(parts.count - pattern.count)).contains { start in
      pattern.indices.allSatisfy { matches(parts[start + $0], pattern[$0]) }
    }
  }

  static func ends(_ parts: [String], with pattern: [String]) -> Bool {
    parts.count >= pattern.count && zip(parts.suffix(pattern.count), pattern).allSatisfy { matches($0, $1) }
  }
}
