import Foundation

/// The engine a page runs in: Dew's Chromium (CEF), or a system WebKit page (`WKWebView`, FairPlay), behind
/// Settings › Advanced › Experimental "Play protected video with WebKit".
public enum PageEngine: String, Sendable, Hashable, CaseIterable, Codable {
  case chromium
  case webkit

  public var other: PageEngine { self == .chromium ? .webkit : .chromium }
  /// The menus' and the bar's name for it.
  public var title: String { self == .chromium ? "Chromium" : "WebKit" }
}

/// Which engine a main-frame navigation should run in. Pure:
/// the caller gathers the facts (`WebKitRouting`) and acts on the answer.
public enum EngineRouter {
  /// Why the engine was picked: logs, tests, and whether the funnel may switch automatically.
  public enum Reason: String, Sendable, Equatable {
    /// Not http(s): nothing to route.
    case notWeb
    /// A frame, or a request that isn't a GET without a body (POST, HEAD, PUT, a 307 that keeps its body): only a
    /// main-frame bodyless GET can be loaded again elsewhere by URL alone.
    case notReplayable
    /// A popup keeps its opener's engine for its whole life (`window.opener`).
    case popup
    /// A sign-in or payment is under way in the page (`EngineSwitchLock`).
    case locked
    /// The person picked the engine for the site (page menu "Open in WebKit" / "Open in Chromium").
    case savedChoice
    /// WebKit couldn't play protected video on the site since this build (`WebKitPlaybackFailures`).
    case savedWebKitFailure
    /// The DRM list matched.
    case list
    /// Nothing says otherwise.
    case current
  }

  public struct Input: Sendable, Equatable {
    public var url: URL
    public var isMainFrame: Bool
    /// The request's method ("GET", "POST", "HEAD"…), uppercase; and whether it carries a body.
    public var method: String
    public var hasBody: Bool
    /// The page's engine now (a new page's: Chromium).
    public var current: PageEngine
    /// The page is a popup or a child another page opened (`window.opener`).
    public var isPopup: Bool
    /// The page's sign-in / payment lock is held (`EngineSwitchLock.isHeld`, after it saw this request).
    public var lockHeld: Bool
    /// The site's saved engine, if the person chose one.
    public var savedChoice: PageEngine?
    /// WebKit failed to play protected video on this site and profile since this build.
    public var savedWebKitFailure: Bool
    /// The DRM list matched the URL.
    public var listMatched: Bool

    public init(url: URL, isMainFrame: Bool = true, method: String = "GET", hasBody: Bool = false, current: PageEngine,
                isPopup: Bool = false, lockHeld: Bool = false, savedChoice: PageEngine? = nil, savedWebKitFailure: Bool = false,
                listMatched: Bool = false) {
      self.url = url; self.isMainFrame = isMainFrame; self.method = method; self.hasBody = hasBody; self.current = current
      self.isPopup = isPopup; self.lockHeld = lockHeld; self.savedChoice = savedChoice; self.savedWebKitFailure = savedWebKitFailure
      self.listMatched = listMatched
    }
  }

  public struct Decision: Sendable, Equatable {
    public var engine: PageEngine
    public var reason: Reason
    /// The engine changes: the page is loaded again in the other engine (`WebKitRouting`).
    public func switches(from current: PageEngine) -> Bool { engine != current }
  }

  /// Only http(s) routes.
  public static func isWeb(_ url: URL) -> Bool {
    let scheme = url.scheme?.lowercased()
    return scheme == "https" || scheme == "http"
  }

  /// A main-frame GET with no body: the only request another engine can make again from its URL.
  public static func isReplayable(isMainFrame: Bool, method: String, hasBody: Bool) -> Bool {
    isMainFrame && method.uppercased() == "GET" && !hasBody
  }

  /// The order is the decision: existing guards ran before (the caller's); then only http(s); only a main-frame GET
  /// with no body; a popup keeps its opener's engine; the lock wins; then the person's saved engine; then the saved
  /// WebKit failure; then the list; else the current engine.
  public static func decide(_ input: Input) -> Decision {
    func keep(_ reason: Reason) -> Decision { Decision(engine: input.current, reason: reason) }
    guard isWeb(input.url) else { return keep(.notWeb) }
    guard isReplayable(isMainFrame: input.isMainFrame, method: input.method, hasBody: input.hasBody) else { return keep(.notReplayable) }
    if input.isPopup { return keep(.popup) }
    if input.lockHeld { return keep(.locked) }
    if let saved = input.savedChoice { return Decision(engine: saved, reason: .savedChoice) }
    if input.listMatched {
      return input.savedWebKitFailure ? Decision(engine: .chromium, reason: .savedWebKitFailure) : Decision(engine: .webkit, reason: .list)
    }
    return keep(.current)
  }
}

/// A page's sign-in and payment lock: while a sign-in, a payment or a form post is under way in a page,
/// it keeps its engine, whatever the list or a saved choice says, so OAuth state, PKCE and SAML relay state stay in the
/// engine that started the chain. It starts at a main-frame navigation that is:
/// - a sign-in: an identity provider's request, a sign-in page or a step of one (`IdentityProviders`, `LeftoverPages`);
/// - a sign-in's answer (`?code=…&state=…`, `#access_token=…`);
/// - an account host of the list (`DRMRouteList.accountHosts`: `accounts.spotify.com`), unless a playback rule of the
///   list matches the address (`www.amazon.com/gp/video/`, `www.itv.com/watch/` are both);
/// - a payment page (a checkout host, or `checkout` / `payment` / `billing` / `subscribe` in the path);
/// - a form post or another request with a body (its 302 / 303 follow-ups are in the chain).
/// It ends once the chain lands on a page that is none of these and that page has finished loading. A false positive
/// only keeps the current engine.
public struct EngineSwitchLock: Sendable, Equatable {
  public private(set) var isHeld = false

  public init() {}

  /// Hosts of payment pages that carry no payment word in their path.
  static let checkoutHosts: Set<String> = [
    "checkout.stripe.com", "pay.stripe.com", "buy.stripe.com", "www.paypal.com", "paypal.com", "pay.google.com",
    "checkout.shopify.com", "secure.checkout.visa.com", "checkout.adyen.com", "pay.amazon.com", "payments.amazon.com",
    "secure.chase.com", "checkout.paddle.com", "pay.braintreegateway.com", "checkout.recurly.com",
  ]
  static let paymentPathWords: Set<String> = ["checkout", "payment", "payments", "billing", "subscribe", "subscription", "purchase", "pay"]

  /// A navigation to `url` starts or keeps the lock by itself. Sign-in and payment pages first; an account host's hint
  /// only where no playback rule matches (`isPlayback`: the list's matcher).
  public static func isLockPage(_ url: URL, accountHosts: Set<String> = DRMRouteList.accountHosts,
                                isPlayback: (URL) -> Bool = { DRMRouteMatcher.shipped.match($0) != nil }) -> Bool {
    if IdentityProviders.isSignInRequest(url) || LeftoverPages.isSignInPage(url) || LeftoverPages.isSignInStep(url) { return true }
    if LeftoverPages.carriesSignInAnswer(url) { return true }
    guard let host = SiteMatching.host(of: url) else { return false }
    if checkoutHosts.contains(host) { return true }
    if url.path.lowercased().split(separator: "/").contains(where: { part in
      paymentPathWords.contains(String(part)) || part.split(whereSeparator: { $0 == "-" || $0 == "_" }).contains { paymentPathWords.contains(String($0)) }
    }) { return true }
    return accountHosts.contains(host) && !isPlayback(url)
  }

  /// A main-frame navigation starts (or is redirected). Returns whether the lock is held for it: redirects and the
  /// landing load inherit it.
  @discardableResult
  public mutating func navigationStarts(to url: URL, method: String, hasBody: Bool, isRedirect: Bool,
                                        accountHosts: Set<String> = DRMRouteList.accountHosts) -> Bool {
    if method.uppercased() != "GET" || hasBody || Self.isLockPage(url, accountHosts: accountHosts) { isHeld = true }
    return isHeld
  }

  /// The main frame finished loading `url` without an error: a page that isn't a sign-in, payment or answer page ends
  /// the chain.
  public mutating func loadFinished(at url: URL?, accountHosts: Set<String> = DRMRouteList.accountHosts) {
    guard isHeld, let url, !Self.isLockPage(url, accountHosts: accountHosts) else { return }
    isHeld = false
  }
}
