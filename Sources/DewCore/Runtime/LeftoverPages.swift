import Foundation

/// Pages that are left behind once they've done their job, and close by themselves:
/// - **App links**: a page that opened another app by itself (Zoom's join page, Slack's, Teams' and Notion's "open in
///   the app" pages) has nothing left to do once the app took the link: it goes back to the page before it in its tab,
///   else it closes and the person is back on the page that opened it (else the page they were on before). A page
///   where the person clicked "Open in app" themselves stays: they're using it.
/// - **Sign-in pages**: a page another page opened for signing in (a subpage or a pop-up) that went to a sign-in page
///   on another site and was sent back to the opener's site, signed in, closes when it doesn't close itself; the opener
///   is shown and reloaded, so the person is signed in where they started. A Peek of a locked page's or a favorite's sign-in
///   link on another site (a bank: `fin.test` → `app.finapp.test/login`) is followed on its own site too, and in a
///   one-page app, whose address changes with no new page (`/login` → `/dashboard`): signed in there, it closes and the
///   page it was opened from goes to the signed-in page, so the page the person was on is signed in. A subpage signed
///   in on its own site stays: it's the person's page.
/// Closing says so in a toast with Undo.
public enum LeftoverPages {
  /// A sign-in page back on its opener's site gets this long after loading to close itself: its script usually hands
  /// the result to the opener first (`window.opener.postMessage`), which closing it early would break.
  public static let signInGrace: TimeInterval = 2

  /// A launcher page that handed its link to an app: the entry to go back to in its tab, the nearest earlier page of
  /// another site (the launcher's own pages, a hash change or a redirect of it, would launch the app again) that isn't
  /// a sign-in page (Google's "Continue" before Superhuman's or Zoom's page that opens the app is spent), or nil when
  /// there's none and the page closes.
  public static func backOffset(in history: [NavigationEntry], from current: URL?) -> Int? {
    let launcherSite = SiteMatching.host(of: current).map(SiteMatching.site(of:))
    return history.filter { entry in
      guard entry.offset < 0, let url = entry.url, let host = SiteMatching.host(of: url), !isSignInPage(url) else { return false }
      return SiteMatching.site(of: host) != launcherSite
    }.max { $0.offset < $1.offset }?.offset
  }

  /// Path words of sign-in pages on any site (GitHub's `/login/oauth/authorize`, Slack's `/openid/connect/authorize`,
  /// Facebook's `/dialog/oauth`, Discord's `/oauth2/authorize`, Zoom's `/signin`, …).
  static let signInPathWords: Set<String> = [
    "oauth", "oauth2", "authorize", "authorization", "auth", "openid", "sso", "saml", "saml2", "login", "signin", "sign-in",
    "sign_in", "log-in", "logon", "sessions", "consent",
  ]

  /// First labels of a site's own sign-in hosts (`accounts.`, `login.`, …).
  static let signInHostLabels: Set<String> = ["accounts", "login", "signin", "auth", "sso", "id", "appleid", "oauth", "secure"]

  /// Path words of a link on a site that starts an identity provider's sign-in (`/auth/google`, `/sso/start`), not the
  /// site's own sign-in form (`/login`, `/signin`).
  static let providerSignInPathWords: Set<String> = ["auth", "oauth", "oauth2", "authorize", "authorization", "openid", "sso", "saml", "saml2"]

  /// `url` is an identity provider's page (Google's account picker, Apple's, Microsoft's, an OAuth client's
  /// `?client_id=…&redirect_uri=…`, GitHub's `/login/oauth/authorize?client_id=…`, a SAML request): it shows in the
  /// sign-in pop-up, never in Peek or in place of a locked page or a favorite. A page only about OAuth (a guide's
  /// `/identity/protocols/oauth2`) isn't one.
  public static func isAuthorizationPage(_ url: URL?) -> Bool { IdentityProviders.isSignInRequest(url) }

  /// `url` is a link on a site that starts an identity provider's sign-in (`/auth/google`): it shows in the sign-in
  /// pop-up, whose page the provider sends back (`window.opener`), not in place.
  static func startsProviderSignIn(_ url: URL) -> Bool {
    let parts = url.path.lowercased().split(separator: "/").map(String.init)
    // The site's own form under such a path (`/auth/login`, `/api/auth/signin`) loads in place; a provider's after it
    // (`/api/auth/signin/google`, `/login/oauth/authorize`) doesn't.
    return parts.contains { providerSignInPathWords.contains($0) } && !(parts.last.map(siteFormPathWords.contains) ?? false)
  }

  /// Path words of a site's own sign-in form.
  static let siteFormPathWords: Set<String> = ["login", "signin", "sign-in", "sign_in", "log-in", "logon", "sessions"]

  /// `url` carries a sign-in's answer for its page to take (`?code=…&state=…`, `#access_token=…`): the page isn't signed
  /// in until it took it, and loading it again elsewhere would spend it twice.
  static func carriesSignInAnswer(_ url: URL) -> Bool {
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let query = components?.queryItems?.map { $0.name.lowercased() } ?? []
    let fragmentText = components?.fragment
    components?.query = fragmentText
    let fragment = components?.queryItems?.map { $0.name.lowercased() } ?? []
    let names = Set(query + fragment)
    return names.contains("code") && names.contains("state") || !names.isDisjoint(with: ["access_token", "id_token"])
  }

  /// `url` is a sign-in page (`isSignInPage`) or on a site's own sign-in host (`login.site.com`): a link to it is a
  /// sign-in link.
  public static func isSignInLink(_ url: URL) -> Bool {
    guard let host = SiteMatching.host(of: url) else { return false }
    let first = host.split(separator: ".").first.map(String.init) ?? ""
    return signInHostLabels.contains(first) || isSignInPage(url)
  }

  /// Path words of the pages on the way of a sign-in that aren't sign-in pages: a forgotten password, a second step, a
  /// code to type or an email to open ("check your email"), an account made on the way. A word of a path part counts
  /// too (`verify-email`, `two-step-verification`, `email-sent`).
  static let signInStepWords: Set<String> = [
    "password", "forgot", "forgot-password", "forgot_password", "reset", "reset-password", "reset_password", "recover",
    "recovery", "verify", "verification", "mfa", "2fa", "2sv", "otp", "totp", "challenge", "two-factor", "two_factor",
    "2-step", "two-step", "signup", "sign-up", "sign_up", "register", "magic", "magic-link", "passwordless", "code",
    "confirm", "approve", "sent", "check-email", "check-your-email", "check-your-inbox", "cvf", "join", "get-started",
    "create-account", "invite", "onboarding",
  ]

  /// `url` is a page on the way of a sign-in: a sign-in link, or a step of it (`signInStepWords`).
  static func isSignInStep(_ url: URL) -> Bool { isSignInLink(url) || hasSignInStepWord(url) }

  static func hasSignInStepWord(_ url: URL) -> Bool {
    url.path.lowercased().split(separator: "/").contains { part in
      signInStepWords.contains(String(part)) || part.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains { signInStepWords.contains(String($0)) }
    }
  }

  /// `url` is a sign-in page (an identity service, or a sign-in path on a site).
  public static func isSignInPage(_ url: URL) -> Bool {
    guard let host = SiteMatching.host(of: url) else { return false }
    if IdentityProviders.isProviderHost(host) { return true }
    let words = url.path.lowercased().split(separator: "/").flatMap { $0.split(separator: ".") }.map(String.init)
    let pathHit = words.contains { signInPathWords.contains($0) }
    if pathHit { return true }
    // An identity provider's request (`?client_id=…&redirect_uri=…`, `SAMLRequest`, …) on a page of another site.
    return IdentityProviders.isSignInRequest(url)
  }

  /// A page another page opened, followed from its first navigation: did it go signing in and get sent back to the
  /// opener's site (`returned`), or, signed in, on to another site (`landedElsewhere`)? `fromSignInPageOnly` (a page
  /// opened at a sign-in link: a subpage, a Peek): only a page opened at a sign-in
  /// link is followed, as one the person opened that signed in by itself on the way (a company's single sign-on) is the
  /// page they wanted; address changes without a new page count (`addressChanged`), and, `followsOwnSite` (a Peek), so
  /// does a sign-in on the opener's own site (`site.com/login` → `site.com/home`). A pop-up is the site's own, so one opened at its
  /// `/google-start` is followed too, for a sign-in on another site.
  public struct SignInTrail: Equatable, Sendable {
    public let openerSite: String
    public private(set) var signingIn = false
    public private(set) var returned = false
    /// Signed in on the way and sent to a page of another site than the opener's.
    public private(set) var landedElsewhere = false
    private let fromSignInPageOnly: Bool
    /// A sign-in on the opener's own site counts (a Peek's): a subpage signed in on its own site is the person's page.
    private let followsOwnSite: Bool
    private var started = false
    private var openedToSignIn = false
    /// The site of the last sign-in page or step: a page of another site after it is where the sign-in sent the page.
    private var signInSite: String?
    /// The page's address as last followed (without its fragment, unless that's a sign-in's answer the page takes and
    /// then clears, `#access_token=…`): an address change to it is the same page.
    private var lastAddress: String?

    public init?(openerURL: URL?, fromSignInPageOnly: Bool = false, followsOwnSite: Bool = false) {
      guard let host = SiteMatching.host(of: openerURL) else { return nil }
      openerSite = SiteMatching.site(of: host)
      self.fromSignInPageOnly = fromSignInPageOnly
      self.followsOwnSite = followsOwnSite
    }

    /// The sign-in ended: back on the opener's site, or on another one.
    public var ended: Bool { returned || landedElsewhere }

    /// A main-frame navigation of the page. `sentByPage`: a redirect, or a navigation the person didn't start (a script,
    /// a form a page posts by itself). `formSubmitted`: the person sent a form (a sign-in form posting to `/session`):
    /// still on the way, as its answer may be a wrong password.
    public mutating func navigated(to url: URL, sentByPage: Bool, formSubmitted: Bool = false) {
      guard let host = SiteMatching.host(of: url) else { return }
      lastAddress = Self.address(url)
      // A Peek's sign-in link may be a site's own sign-in host (`login.site.com`); a subpage's must be a sign-in page.
      if !started {
        started = true
        openedToSignIn = !fromSignInPageOnly || (followsOwnSite ? LeftoverPages.isSignInLink(url) : LeftoverPages.isSignInPage(url))
      }
      guard openedToSignIn else { return }
      let site = SiteMatching.site(of: host)
      let onOpenerSite = site == openerSite
      // On the way: a sign-in page (on the opener's site only for a page opened at a sign-in link), or a step after one
      // on the site signing in (or another site, as a second identity service). Back on the opener's site from another
      // site's sign-in, a sign-in path (`/auth/callback`) is where it was sent, but a step (`/2fa`, `/signup`) isn't done.
      // On another site, an answer the page hasn't taken yet (`/?code=…&state=…`) isn't signed in either.
      let onTheWay = signingIn ? LeftoverPages.isSignInStep(url) && (site == signInSite || !onOpenerSite)
                                 || onOpenerSite && LeftoverPages.hasSignInStepWord(url)
                                 || !onOpenerSite && LeftoverPages.carriesSignInAnswer(url)
                               : LeftoverPages.isSignInLink(url) && (!onOpenerSite || followsOwnSite)
      if onTheWay {
        signingIn = true
        signInSite = site
        returned = false
        landedElsewhere = false
        return
      }
      guard signingIn else { return }
      if sentByPage {
        returned = onOpenerSite
        landedElsewhere = !onOpenerSite
      } else if formSubmitted {
        returned = false
        landedElsewhere = false
      } else if onOpenerSite {
        // The person went back to the opener's site themselves (a link): not a sign-in that ended.
        signingIn = false
        signInSite = nil
        returned = false
        landedElsewhere = false
      } else {
        // A link on the way (another page of the identity service).
        returned = false
        landedElsewhere = false
      }
    }

    /// The page's address changed: a one-page app's route (`history.pushState`, no new page; a sign-in form that
    /// signed in shows the app at once), followed as a navigation the page made, for a page opened at a sign-in link.
    /// The address a navigation already brought is no change.
    public mutating func addressChanged(to url: URL) {
      guard fromSignInPageOnly, Self.address(url) != lastAddress else { return }
      navigated(to: url, sentByPage: true)
    }

    private static func address(_ url: URL) -> String {
      var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
      if !LeftoverPages.carriesSignInAnswer(url) { components?.fragment = nil }
      return components?.string ?? url.absoluteString
    }
  }
}
